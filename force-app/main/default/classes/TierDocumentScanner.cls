/**
 * TierDocumentScanner
 * --------------------------------------------------------------------
 * Reads the files attached to a record, works out which Tier_List_Item__c
 * requirements they satisfy, and reports what is still missing.
 *
 * Built for mortgage origination, where the gap between "approved" and
 * "clear to close" is almost entirely a list of documents nobody has sent
 * yet. It is not mortgage-specific though: any Tier_List_Item__c that
 * carries Document_Keywords__c takes part.
 *
 * WHAT IT CAN AND CANNOT READ
 *
 * Apex cannot parse PDF, DOCX or scanned images — there is no decoder for
 * them in the language and no OCR in the runtime. So the scanner works at
 * two levels, and is explicit about which one produced each result:
 *
 *   1. File body. For text-shaped files (txt, csv, json, xml, html, md,
 *      eml and friends) the bytes are decoded and searched, and an
 *      Extraction_Pattern__c can pull a figure straight out of the
 *      content. This is a real extraction.
 *   2. File metadata. For everything else only the name, title and
 *      description are searched, plus TextPreview where the platform has
 *      populated it. A hit here says the document arrived; it says nothing
 *      about what is inside.
 *
 * The distinction matters, so a requirement that matched on metadata alone
 * is reported as needing a human to confirm it, and Extraction_Notes__c
 * records which level the match came from. A processor chasing a borrower
 * needs to know the difference between "no bank statement" and "a bank
 * statement we could not read the balance out of".
 *
 * To put real extraction behind the binary formats, have whatever does the
 * OCR — Einstein, an Agentforce action, an external service — write its
 * output back to the file's ContentVersion Description, or attach the text
 * as a second file. Both are searched, so nothing here needs to change.
 *
 * SAFETY
 *
 * The scanner only ever marks things done. It never un-ticks a requirement
 * a person ticked, and it ignores any item with no Document_Keywords__c, so
 * judgement calls stay with the human who made them.
 */
public with sharing class TierDocumentScanner {

    /**
     * Extensions whose bytes are worth decoding. Everything else is matched
     * on metadata only. RTF is included because its markup is still ASCII
     * text that keyword matching survives.
     */
    private static final Set<String> READABLE_EXTENSIONS = new Set<String>{
        'txt', 'csv', 'tsv', 'json', 'xml', 'htm', 'html',
        'md', 'log', 'eml', 'rtf', 'yaml', 'yml'
    };

    /** Per-file ceiling on bytes pulled into heap. */
    private static final Integer MAX_BYTES_PER_FILE = 500000;

    /** Total ceiling across every file in one scan, to stay inside heap. */
    private static final Integer MAX_BYTES_TOTAL = 3000000;

    /** Files considered in one pass. */
    private static final Integer MAX_FILES = 200;

    // ------------------------------------------------------------------
    // Wire shapes
    // ------------------------------------------------------------------

    public class FileSummary {
        @AuraEnabled public String  fileId;
        @AuraEnabled public String  name;
        @AuraEnabled public String  extension;
        @AuraEnabled public Integer sizeBytes;
        /** True when the body was decoded, false when only metadata was read. */
        @AuraEnabled public Boolean bodyRead;
        /** Requirements this file satisfied, for the "what was this used for" view. */
        @AuraEnabled public List<String> satisfies;
    }

    public class RequirementResult {
        @AuraEnabled public String  itemId;
        @AuraEnabled public String  label;
        @AuraEnabled public String  category;
        @AuraEnabled public Decimal percent;
        /** What is still outstanding, in the words a borrower can act on. */
        @AuraEnabled public String  remaining;
        @AuraEnabled public String  howToComplete;
        @AuraEnabled public String  evidenceFileId;
        @AuraEnabled public String  evidenceFileName;
        @AuraEnabled public Decimal extractedValue;
        @AuraEnabled public String  notes;
        /** True when a person has to confirm a metadata-only match. */
        @AuraEnabled public Boolean needsReview;
        /** True when no keywords are set, so the scanner never had a say. */
        @AuraEnabled public Boolean manualOnly;
    }

    public class ScanResult {
        @AuraEnabled public String  tierId;
        @AuraEnabled public String  tierName;
        @AuraEnabled public String  subjectName;
        @AuraEnabled public String  currentTier;
        @AuraEnabled public String  nextTier;
        @AuraEnabled public Integer filesFound;
        @AuraEnabled public Integer filesBodyRead;
        @AuraEnabled public Integer requirementsTotal;
        @AuraEnabled public Integer satisfiedNow;
        @AuraEnabled public Integer changedByThisScan;
        @AuraEnabled public List<RequirementResult> satisfied;
        @AuraEnabled public List<RequirementResult> missing;
        @AuraEnabled public List<FileSummary>       files;
        /** Files that matched no requirement at all. */
        @AuraEnabled public List<String> unrecognisedFiles;
    }

    /** One attached file, from either the Files or the legacy Attachment side. */
    private class ScannedFile {
        Id      fileId;
        String  name;
        String  extension;
        Integer sizeBytes;
        Boolean bodyRead = false;
        /** Lowercased name, title, description, preview and body, for keyword hits. */
        String  haystack;
        /** Original-case body text, for Extraction_Pattern__c. Null when not decoded. */
        String  bodyText;
        List<String> satisfies = new List<String>();
    }

    // ------------------------------------------------------------------
    // Entry point
    // ------------------------------------------------------------------

    /**
     * @param recordId Any record the ring sits on — a Case, Account,
     *                 Contact, Tier__c, or anything pointed at by
     *                 Related_Record_Id__c.
     */
    @AuraEnabled
    public static ScanResult scan(Id recordId) {
        if (recordId == null) {
            throw new AuraHandledException('No record id was supplied to the document scanner.');
        }

        Id tierId = TierProgressController.resolveTierId(recordId);
        if (tierId == null) {
            throw new AuraHandledException(
                'No tier is tracked against this record, so there is no document checklist to scan against.');
        }

        List<Tier__c> tiers = [
            SELECT Id, Name, Current_Tier__c, Next_Tier__c,
                   Account__c, Account__r.Name,
                   Contact__c, Contact__r.Name,
                   Related_Record_Id__c
            FROM Tier__c
            WHERE Id = :tierId
            WITH USER_MODE
            LIMIT 1
        ];
        if (tiers.isEmpty()) {
            throw new AuraHandledException('That tier is no longer readable.');
        }
        Tier__c tier = tiers[0];

        List<ScannedFile> files = loadFiles(recordId, tier);

        List<Tier_List_Item__c> items = [
            SELECT Id, Name, Category__c, Measure_Type__c, Completed__c,
                   Current_Value__c, Target_Value__c, Unit__c, Weight__c,
                   Sequence__c, How_To_Complete__c,
                   Document_Keywords__c, Extraction_Pattern__c,
                   Evidence_File_Id__c, Evidence_File_Name__c
            FROM Tier_List_Item__c
            WHERE Tier__c = :tierId
            WITH USER_MODE
            ORDER BY Sequence__c ASC NULLS LAST, Name ASC
        ];

        return match(tier, items, files);
    }

    // ------------------------------------------------------------------
    // Gathering files
    // ------------------------------------------------------------------

    /**
     * Files linked to the record the component sits on, plus anything hanging
     * off the tier's own subject. A mortgage tier normally lives on the Case
     * the borrower is emailing into, but the W-2 might have been dropped on
     * the Account, so both are swept.
     *
     * Both storage models are read. Modern orgs put email-to-case
     * attachments in Files (ContentDocument); orgs with the legacy setting
     * still create Attachment rows, and a mortgage file is exactly the kind
     * of long-lived record that ends up with some of each.
     */
    private static List<ScannedFile> loadFiles(Id recordId, Tier__c tier) {
        Set<Id> entityIds = new Set<Id>{ recordId };
        if (tier.Account__c != null) {
            entityIds.add(tier.Account__c);
        }
        if (tier.Contact__c != null) {
            entityIds.add(tier.Contact__c);
        }
        Id pointer = asId(tier.Related_Record_Id__c);
        if (pointer != null) {
            entityIds.add(pointer);
        }

        List<ScannedFile> out = new List<ScannedFile>();
        out.addAll(loadContentFiles(entityIds));
        out.addAll(loadLegacyAttachments(entityIds));
        return out;
    }

    private static List<ScannedFile> loadContentFiles(Set<Id> entityIds) {
        Set<Id> docIds = new Set<Id>();
        for (ContentDocumentLink link : [
            SELECT ContentDocumentId
            FROM ContentDocumentLink
            WHERE LinkedEntityId IN :entityIds
            WITH USER_MODE
            LIMIT :MAX_FILES
        ]) {
            docIds.add(link.ContentDocumentId);
        }
        if (docIds.isEmpty()) {
            return new List<ScannedFile>();
        }

        // Metadata first. VersionData is deliberately not in this query: it
        // would pull every byte of every file into heap, including the PDFs
        // there is no point decoding.
        Map<Id, ScannedFile> byVersionId = new Map<Id, ScannedFile>();
        List<Id> toDecode = new List<Id>();
        Integer budget = MAX_BYTES_TOTAL;

        for (ContentVersion v : [
            SELECT Id, ContentDocumentId, Title, FileExtension, ContentSize,
                   Description, TextPreview
            FROM ContentVersion
            WHERE ContentDocumentId IN :docIds AND IsLatest = true
            WITH USER_MODE
        ]) {
            ScannedFile f = new ScannedFile();
            f.fileId    = v.ContentDocumentId;
            f.extension = v.FileExtension == null ? '' : v.FileExtension.toLowerCase();
            f.name      = v.Title == null ? '' : v.Title;
            if (f.extension != '') {
                f.name += '.' + f.extension;
            }
            f.sizeBytes = v.ContentSize;
            f.haystack  = join(new List<String>{ f.name, v.Description, v.TextPreview });

            Integer size = v.ContentSize == null ? 0 : v.ContentSize;
            if (READABLE_EXTENSIONS.contains(f.extension)
                    && size > 0 && size <= MAX_BYTES_PER_FILE && size <= budget) {
                budget -= size;
                toDecode.add(v.Id);
            }
            byVersionId.put(v.Id, f);
        }

        if (!toDecode.isEmpty()) {
            for (ContentVersion v : [
                SELECT Id, VersionData
                FROM ContentVersion
                WHERE Id IN :toDecode
                WITH USER_MODE
            ]) {
                ScannedFile f = byVersionId.get(v.Id);
                String text = decode(v.VersionData);
                if (f != null && text != null) {
                    f.bodyRead = true;
                    f.bodyText = text;
                    f.haystack += ' ' + text.toLowerCase();
                }
            }
        }

        return byVersionId.values();
    }

    private static List<ScannedFile> loadLegacyAttachments(Set<Id> entityIds) {
        List<ScannedFile> out = new List<ScannedFile>();
        Integer budget = MAX_BYTES_TOTAL;

        for (Attachment a : [
            SELECT Id, Name, Description, BodyLength
            FROM Attachment
            WHERE ParentId IN :entityIds
            WITH USER_MODE
            LIMIT :MAX_FILES
        ]) {
            ScannedFile f = new ScannedFile();
            f.fileId    = a.Id;
            f.name      = a.Name == null ? '' : a.Name;
            f.extension = extensionOf(f.name);
            f.sizeBytes = a.BodyLength;
            f.haystack  = join(new List<String>{ f.name, a.Description });
            out.add(f);
        }

        // Bodies in a second pass, same reasoning as ContentVersion above.
        Map<Id, ScannedFile> readable = new Map<Id, ScannedFile>();
        for (ScannedFile f : out) {
            Integer size = f.sizeBytes == null ? 0 : f.sizeBytes;
            if (READABLE_EXTENSIONS.contains(f.extension)
                    && size > 0 && size <= MAX_BYTES_PER_FILE && size <= budget) {
                budget -= size;
                readable.put(f.fileId, f);
            }
        }
        if (!readable.isEmpty()) {
            for (Attachment a : [
                SELECT Id, Body FROM Attachment WHERE Id IN :readable.keySet() WITH USER_MODE
            ]) {
                ScannedFile f = readable.get(a.Id);
                String text = decode(a.Body);
                if (f != null && text != null) {
                    f.bodyRead = true;
                    f.bodyText = text;
                    f.haystack += ' ' + text.toLowerCase();
                }
            }
        }

        return out;
    }

    // ------------------------------------------------------------------
    // Matching
    // ------------------------------------------------------------------

    private static ScanResult match(
        Tier__c tier, List<Tier_List_Item__c> items, List<ScannedFile> files
    ) {
        ScanResult r = new ScanResult();
        r.tierId      = tier.Id;
        r.tierName    = tier.Name;
        r.currentTier = tier.Current_Tier__c;
        r.nextTier    = tier.Next_Tier__c;
        r.subjectName = tier.Account__r != null ? tier.Account__r.Name
                      : tier.Contact__r != null ? tier.Contact__r.Name
                      : null;
        r.satisfied   = new List<RequirementResult>();
        r.missing     = new List<RequirementResult>();
        r.files       = new List<FileSummary>();
        r.unrecognisedFiles = new List<String>();

        r.filesFound        = files.size();
        r.filesBodyRead     = 0;
        r.requirementsTotal = items.size();
        r.satisfiedNow      = 0;
        r.changedByThisScan = 0;

        for (ScannedFile f : files) {
            if (f.bodyRead) {
                r.filesBodyRead++;
            }
        }

        DateTime scannedAt = DateTime.now();
        List<Tier_List_Item__c> toUpdate = new List<Tier_List_Item__c>();

        for (Tier_List_Item__c item : items) {
            RequirementResult res = new RequirementResult();
            res.itemId        = item.Id;
            res.label         = item.Name;
            res.category      = String.isBlank(item.Category__c) ? 'General' : item.Category__c;
            res.howToComplete = item.How_To_Complete__c;
            res.manualOnly    = String.isBlank(item.Document_Keywords__c);
            res.needsReview   = false;

            Boolean wasComplete = isComplete(item);

            if (res.manualOnly) {
                // No keywords, so the scanner has no opinion. Report it as it
                // stands rather than pretending it was checked.
                res.notes = 'No document keywords set, so this one is for a person to confirm.';
                finish(r, res, item, wasComplete);
                continue;
            }

            ScannedFile hit = firstFileMatching(item.Document_Keywords__c, files);

            if (hit == null) {
                res.notes = files.isEmpty()
                    ? 'Nothing is attached to this record yet.'
                    : 'None of the ' + files.size() + ' attached file(s) mention '
                      + item.Document_Keywords__c + '.';
                item.Extraction_Notes__c = res.notes;
                item.Last_Scanned__c     = scannedAt;
                toUpdate.add(item);
                finish(r, res, item, wasComplete);
                continue;
            }

            hit.satisfies.add(item.Name);
            res.evidenceFileId   = hit.fileId;
            res.evidenceFileName = hit.name;
            item.Evidence_File_Id__c   = truncate(String.valueOf(hit.fileId), 18);
            item.Evidence_File_Name__c = truncate(hit.name, 255);
            item.Last_Scanned__c       = scannedAt;

            List<String> note = new List<String>{
                'Matched "' + hit.name + '" on ' + (hit.bodyRead ? 'file content' : 'file name only') + '.'
            };

            if (item.Measure_Type__c == 'Numeric') {
                // A figure is wanted, not just the document. Keyword hit alone
                // does not finish the requirement.
                Decimal value = String.isBlank(item.Extraction_Pattern__c)
                    ? null
                    : extractNumber(item.Extraction_Pattern__c, hit.bodyText);

                if (value != null) {
                    item.Current_Value__c = value;
                    res.extractedValue    = value;
                    note.add('Read ' + value + ' out of the document.');
                } else if (String.isBlank(item.Extraction_Pattern__c)) {
                    res.needsReview = true;
                    note.add('No extraction pattern on this item, so the figure needs entering by hand.');
                } else if (!hit.bodyRead) {
                    res.needsReview = true;
                    note.add('The document arrived but its format cannot be read in Apex, '
                             + 'so the figure needs entering by hand or extracting upstream.');
                } else {
                    res.needsReview = true;
                    note.add('The document was read but the extraction pattern did not match, '
                             + 'so the figure could not be taken from it.');
                }
            } else {
                item.Completed__c = true;
                if (!hit.bodyRead) {
                    res.needsReview = true;
                    note.add('Ticked on the file name. Worth a glance to confirm the contents.');
                }
            }

            res.notes = String.join(note, ' ');
            item.Extraction_Notes__c = truncate(res.notes, 2000);
            toUpdate.add(item);
            finish(r, res, item, wasComplete);
        }

        for (ScannedFile f : files) {
            FileSummary fs = new FileSummary();
            fs.fileId    = f.fileId;
            fs.name      = f.name;
            fs.extension = f.extension;
            fs.sizeBytes = f.sizeBytes;
            fs.bodyRead  = f.bodyRead;
            fs.satisfies = f.satisfies;
            r.files.add(fs);
            if (f.satisfies.isEmpty()) {
                r.unrecognisedFiles.add(f.name);
            }
        }

        if (!toUpdate.isEmpty()) {
            Database.update(toUpdate, AccessLevel.USER_MODE);
        }

        return r;
    }

    /**
     * Recomputes the item's state after any change and files it under
     * satisfied or missing, counting the ones this scan actually moved.
     */
    private static void finish(
        ScanResult r, RequirementResult res, Tier_List_Item__c item, Boolean wasComplete
    ) {
        Boolean nowComplete = isComplete(item);
        res.percent   = percentOf(item);
        res.remaining = remainingText(item);

        if (nowComplete) {
            r.satisfiedNow++;
            r.satisfied.add(res);
            if (!wasComplete) {
                r.changedByThisScan++;
            }
        } else {
            r.missing.add(res);
        }
    }

    private static ScannedFile firstFileMatching(String keywordList, List<ScannedFile> files) {
        for (String raw : keywordList.split(',')) {
            String keyword = raw == null ? '' : raw.trim().toLowerCase();
            if (keyword == '') {
                continue;
            }
            for (ScannedFile f : files) {
                if (f.haystack != null && f.haystack.contains(keyword)) {
                    return f;
                }
            }
        }
        return null;
    }

    /**
     * Runs the item's pattern over the document text. The pattern is author
     * supplied, so a bad one is a data problem rather than a reason to fail
     * the whole scan — it is swallowed and reported through the notes.
     *
     * Matching runs against the original text, not a lowercased copy, so a
     * pattern can be case-sensitive. Use an inline (?i) for case-insensitive.
     */
    private static Decimal extractNumber(String pattern, String text) {
        if (String.isBlank(text)) {
            return null;
        }
        try {
            Pattern compiled = Pattern.compile(pattern);
            Matcher m = compiled.matcher(text);
            if (!m.find() || m.groupCount() < 1) {
                return null;
            }
            String captured = m.group(1);
            if (String.isBlank(captured)) {
                return null;
            }
            String cleaned = captured.replaceAll('[^0-9.\\-]', '');
            if (cleaned == '' || cleaned == '-' || cleaned == '.') {
                return null;
            }
            return Decimal.valueOf(cleaned);
        } catch (Exception ignored) {
            // Bad regex, no capture group, or unparseable capture.
            return null;
        }
    }

    // ------------------------------------------------------------------
    // Small helpers
    // ------------------------------------------------------------------

    /**
     * Mirrors TierProgressController.itemPercent. Kept here rather than
     * reaching for the roll-up because the scanner has just changed the
     * child rows and roll-ups recalculate asynchronously.
     */
    private static Decimal percentOf(Tier_List_Item__c item) {
        if (item.Measure_Type__c == 'Numeric') {
            Decimal target = item.Target_Value__c;
            if (target == null || target <= 0) {
                return 0;
            }
            Decimal current = item.Current_Value__c == null ? 0 : item.Current_Value__c;
            if (current <= 0) {
                return 0;
            }
            Decimal percent = current / target * 100;
            if (percent > 100) {
                percent = 100;
            }
            return percent.setScale(1, System.RoundingMode.HALF_UP);
        }
        return item.Completed__c == true ? 100 : 0;
    }

    private static Boolean isComplete(Tier_List_Item__c item) {
        return percentOf(item) >= 100;
    }

    private static String remainingText(Tier_List_Item__c item) {
        if (item.Measure_Type__c != 'Numeric') {
            return item.Completed__c == true ? 'Received' : 'Not received yet';
        }
        Decimal target = item.Target_Value__c;
        if (target == null || target <= 0) {
            return 'No target set';
        }
        Decimal current = item.Current_Value__c == null ? 0 : item.Current_Value__c;
        String unit = String.isBlank(item.Unit__c) ? '' : ' ' + item.Unit__c.trim();
        String text = plain(current) + ' of ' + plain(target) + unit;
        Decimal gap = target - current;
        if (gap > 0) {
            text += ' · ' + plain(gap) + unit + ' to go';
        }
        return text;
    }

    private static String plain(Decimal value) {
        if (value == null) {
            return '0';
        }
        return value.setScale(2, System.RoundingMode.HALF_UP)
                    .stripTrailingZeros()
                    .toPlainString();
    }

    /** Lowercased concatenation, skipping the nulls. */
    private static String join(List<String> parts) {
        List<String> kept = new List<String>();
        for (String part : parts) {
            if (!String.isBlank(part)) {
                kept.add(part.toLowerCase());
            }
        }
        return String.join(kept, ' ');
    }

    private static String extensionOf(String fileName) {
        if (String.isBlank(fileName) || !fileName.contains('.')) {
            return '';
        }
        return fileName.substring(fileName.lastIndexOf('.') + 1).toLowerCase();
    }

    /** Blob bytes as text, or null when they are not valid UTF-8. */
    private static String decode(Blob body) {
        if (body == null) {
            return null;
        }
        try {
            return body.toString();
        } catch (Exception ignored) {
            return null;
        }
    }

    private static String truncate(String value, Integer max) {
        if (value == null || value.length() <= max) {
            return value;
        }
        return value.substring(0, max);
    }

    private static Id asId(String raw) {
        if (String.isBlank(raw)) {
            return null;
        }
        try {
            return Id.valueOf(raw.trim());
        } catch (Exception ignored) {
            return null;
        }
    }
}
