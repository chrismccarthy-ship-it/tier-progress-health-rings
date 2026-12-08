/**
 * TierDocumentScannerTest
 * --------------------------------------------------------------------
 * Covers both levels the scanner works at — a decoded file body and a
 * name-only match — because the whole point of the class is telling those
 * two apart, and the difference is what a processor acts on.
 *
 * Files are linked to an Account rather than a Case. The scanner treats
 * every LinkedEntityId identically, so the coverage is the same, and a Case
 * insert drags in whatever automation the org has on Case creation — which
 * is exactly what broke three tests in TierProgressControllerTest before
 * they were rewritten to stop doing it.
 */
@isTest
private class TierDocumentScannerTest {

    // ------------------------------------------------------------------
    // Fixtures
    // ------------------------------------------------------------------

    private static Account newAccount() {
        Account a = new Account(Name = 'Whitfield Household');
        insert a;
        return a;
    }

    private static Tier__c newMortgageTier(Id accountId) {
        Tier__c t = new Tier__c(
            Name            = 'Whitfield - Verified Approval',
            Account__c      = accountId,
            Program__c      = 'Mortgage',
            Current_Tier__c = 'Prequalified',
            Next_Tier__c    = 'Verified Approval',
            Status__c       = 'In Progress'
        );
        insert t;
        return t;
    }

    private static Tier_List_Item__c docItem(
        Id tierId, String name, String category, String keywords
    ) {
        return new Tier_List_Item__c(
            Name                 = name,
            Tier__c              = tierId,
            Category__c          = category,
            Measure_Type__c      = 'Checkbox',
            Completed__c         = false,
            Weight__c            = 1,
            Document_Keywords__c = keywords
        );
    }

    private static Tier_List_Item__c figureItem(
        Id tierId, String name, String keywords, String pattern, Decimal target
    ) {
        return new Tier_List_Item__c(
            Name                  = name,
            Tier__c               = tierId,
            Category__c           = 'Borrower',
            Measure_Type__c       = 'Numeric',
            Target_Value__c       = target,
            Unit__c               = 'USD',
            Weight__c             = 1,
            Document_Keywords__c  = keywords,
            Extraction_Pattern__c = pattern
        );
    }

    /** A Files-style attachment whose bytes the scanner will decode. */
    private static Id attachFile(Id linkTo, String fileName, String body) {
        ContentVersion cv = new ContentVersion(
            Title         = fileName.substringBeforeLast('.'),
            PathOnClient  = fileName,
            VersionData   = Blob.valueOf(body)
        );
        insert cv;

        Id docId = [SELECT ContentDocumentId FROM ContentVersion WHERE Id = :cv.Id].ContentDocumentId;
        insert new ContentDocumentLink(
            LinkedEntityId = linkTo,
            ContentDocumentId = docId,
            ShareType = 'V'
        );
        return docId;
    }

    // ------------------------------------------------------------------
    // Reading the file body
    // ------------------------------------------------------------------

    @isTest
    static void testReadsTextFileAndTicksCheckboxItem() {
        Account a = newAccount();
        Tier__c t = newMortgageTier(a.Id);
        insert docItem(t.Id, 'Most recent W-2', 'Borrower', 'w-2,w2,wage and tax statement');

        attachFile(a.Id, 'W2_2025.txt',
            'FORM W-2 Wage and Tax Statement 2025\nEmployer: Acme Corp\nWages: 81,400.00\n');

        Test.startTest();
        TierDocumentScanner.ScanResult r = TierDocumentScanner.scan(a.Id);
        Test.stopTest();

        System.assertEquals(1, r.filesFound, 'One file is attached');
        System.assertEquals(1, r.filesBodyRead, 'A .txt body should be decoded');
        System.assertEquals(1, r.satisfiedNow, 'The W-2 requirement should be satisfied');
        System.assertEquals(1, r.changedByThisScan, 'The scan is what satisfied it');
        System.assert(r.missing.isEmpty(), 'Nothing should be left outstanding');

        System.assertEquals('W2_2025.txt', r.satisfied[0].evidenceFileName,
            'The file that satisfied it should be named');
        System.assertEquals(false, r.satisfied[0].needsReview,
            'A content match needs no human confirmation');

        Tier_List_Item__c stored = [
            SELECT Completed__c, Evidence_File_Name__c, Extraction_Notes__c, Last_Scanned__c
            FROM Tier_List_Item__c WHERE Tier__c = :t.Id LIMIT 1
        ];
        System.assertEquals(true, stored.Completed__c, 'Completed__c should be written back');
        System.assertNotEquals(null, stored.Last_Scanned__c, 'The scan should be timestamped');
        System.assert(stored.Extraction_Notes__c.contains('file content'),
            'Notes should say the match came from the body, got: ' + stored.Extraction_Notes__c);
    }

    @isTest
    static void testExtractsNumberFromDocumentText() {
        Account a = newAccount();
        Tier__c t = newMortgageTier(a.Id);
        insert figureItem(t.Id, 'Verified gross monthly income',
            'pay stub,earnings statement',
            'Gross pay[^0-9]{0,20}([0-9,]+(?:\\.[0-9]{2})?)',
            6500);

        attachFile(a.Id, 'PayStub_Nov.txt',
            'ACME CORP EARNINGS STATEMENT\nPay stub period 01/11 - 15/11\n'
            + 'Gross pay   6,750.00\nNet pay     4,980.11\n');

        Test.startTest();
        TierDocumentScanner.ScanResult r = TierDocumentScanner.scan(a.Id);
        Test.stopTest();

        System.assertEquals(1, r.satisfiedNow, 'Extracted income clears the target');
        System.assertEquals(6750.00, r.satisfied[0].extractedValue,
            'The figure should be read out of the document, commas stripped');

        Tier_List_Item__c stored = [
            SELECT Current_Value__c FROM Tier_List_Item__c WHERE Tier__c = :t.Id LIMIT 1
        ];
        System.assertEquals(6750.00, stored.Current_Value__c,
            'Current_Value__c should hold the extracted figure');
    }

    @isTest
    static void testPatternThatDoesNotMatchLeavesItemOutstandingWithAReason() {
        Account a = newAccount();
        Tier__c t = newMortgageTier(a.Id);
        insert figureItem(t.Id, 'Average daily balance',
            'bank statement',
            'Average daily balance[^0-9]{0,20}([0-9,]+)',
            12000);

        // The document arrived, and is readable, but does not carry the figure.
        attachFile(a.Id, 'BankStatement_Oct.txt',
            'FIRST COASTAL BANK STATEMENT\nOctober 2025\nClosing balance 14,200.00\n');

        Test.startTest();
        TierDocumentScanner.ScanResult r = TierDocumentScanner.scan(a.Id);
        Test.stopTest();

        System.assertEquals(0, r.satisfiedNow, 'No figure means the requirement is not met');
        System.assertEquals(1, r.missing.size(), 'It should still be reported as missing');

        TierDocumentScanner.RequirementResult miss = r.missing[0];
        System.assertEquals(true, miss.needsReview, 'A readable near-miss needs a person');
        System.assertEquals('BankStatement_Oct.txt', miss.evidenceFileName,
            'The file that arrived should still be recorded');
        System.assert(miss.notes.contains('extraction pattern did not match'),
            'The reason should distinguish this from a missing document, got: ' + miss.notes);
    }

    // ------------------------------------------------------------------
    // Name-only matching
    // ------------------------------------------------------------------

    @isTest
    static void testBinaryFileMatchesOnNameButFlagsForReview() {
        Account a = newAccount();
        Tier__c t = newMortgageTier(a.Id);
        insert docItem(t.Id, 'Full interior appraisal', 'Property', 'appraisal');

        // .pdf is not in READABLE_EXTENSIONS, so the body is never decoded
        // even though these bytes happen to be text.
        attachFile(a.Id, 'Appraisal_Report.pdf', 'Uniform Residential Appraisal Report');

        Test.startTest();
        TierDocumentScanner.ScanResult r = TierDocumentScanner.scan(a.Id);
        Test.stopTest();

        System.assertEquals(1, r.filesFound, 'The PDF should still be seen');
        System.assertEquals(0, r.filesBodyRead, 'A PDF body must not be decoded');
        System.assertEquals(1, r.satisfiedNow, 'The name alone satisfies a checkbox item');
        System.assertEquals(true, r.satisfied[0].needsReview,
            'A name-only match should ask for human confirmation');
        System.assert(r.satisfied[0].notes.contains('file name only'),
            'Notes should say the match was on the name, got: ' + r.satisfied[0].notes);
    }

    @isTest
    static void testBinaryNumericItemCannotBeScoredAndSaysSo() {
        Account a = newAccount();
        Tier__c t = newMortgageTier(a.Id);
        insert figureItem(t.Id, 'Appraised value', 'appraisal',
            'Appraised value[^0-9]{0,20}([0-9,]+)', 450000);

        attachFile(a.Id, 'Appraisal_Report.pdf', 'Appraised value 455,000');

        Test.startTest();
        TierDocumentScanner.ScanResult r = TierDocumentScanner.scan(a.Id);
        Test.stopTest();

        System.assertEquals(0, r.satisfiedNow, 'An unreadable format cannot satisfy a figure');
        System.assertEquals(true, r.missing[0].needsReview, 'It needs a person');
        System.assert(r.missing[0].notes.contains('cannot be read in Apex'),
            'The note should name the format as the blocker, got: ' + r.missing[0].notes);
    }

    // ------------------------------------------------------------------
    // Nothing to go on
    // ------------------------------------------------------------------

    @isTest
    static void testNothingAttachedReportsEveryRequirementMissing() {
        Account a = newAccount();
        Tier__c t = newMortgageTier(a.Id);
        insert new List<Tier_List_Item__c>{
            docItem(t.Id, 'Most recent W-2', 'Borrower', 'w-2'),
            docItem(t.Id, 'Homeowners insurance binder', 'Property', 'insurance')
        };

        Test.startTest();
        TierDocumentScanner.ScanResult r = TierDocumentScanner.scan(a.Id);
        Test.stopTest();

        System.assertEquals(0, r.filesFound, 'Nothing is attached');
        System.assertEquals(2, r.missing.size(), 'Both requirements are outstanding');
        System.assertEquals(0, r.satisfiedNow, 'Nothing can be satisfied');
        System.assert(r.missing[0].notes.contains('Nothing is attached'),
            'An empty record should say so plainly, got: ' + r.missing[0].notes);
    }

    @isTest
    static void testItemWithoutKeywordsIsLeftToAPerson() {
        Account a = newAccount();
        Tier__c t = newMortgageTier(a.Id);
        Tier_List_Item__c manual = docItem(t.Id, 'Underwriter sign-off', 'Borrower', null);
        insert manual;

        attachFile(a.Id, 'W2_2025.txt', 'FORM W-2 Wage and Tax Statement');

        Test.startTest();
        TierDocumentScanner.ScanResult r = TierDocumentScanner.scan(a.Id);
        Test.stopTest();

        System.assertEquals(1, r.missing.size(), 'It is still outstanding');
        System.assertEquals(true, r.missing[0].manualOnly,
            'An item with no keywords should be flagged as the scanner having no say');

        Tier_List_Item__c stored = [
            SELECT Completed__c, Last_Scanned__c
            FROM Tier_List_Item__c WHERE Id = :manual.Id
        ];
        System.assertEquals(false, stored.Completed__c, 'The scanner must not tick it');
        System.assertEquals(null, stored.Last_Scanned__c,
            'An item the scanner ignores should not look as though it was checked');
    }

    @isTest
    static void testScannerNeverUnticksACompletedItem() {
        Account a = newAccount();
        Tier__c t = newMortgageTier(a.Id);

        // Ticked by a person, and no file mentions it.
        Tier_List_Item__c done = docItem(t.Id, 'Photo identification', 'Borrower', 'drivers license,passport');
        done.Completed__c = true;
        insert done;

        Test.startTest();
        TierDocumentScanner.ScanResult r = TierDocumentScanner.scan(a.Id);
        Test.stopTest();

        System.assertEquals(1, r.satisfiedNow, 'It was already satisfied and stays so');
        System.assertEquals(0, r.changedByThisScan, 'This scan changed nothing');
        System.assertEquals(true,
            [SELECT Completed__c FROM Tier_List_Item__c WHERE Id = :done.Id].Completed__c,
            'A human tick must survive a scan that found no evidence');
    }

    @isTest
    static void testUnrecognisedFilesAreReported() {
        Account a = newAccount();
        Tier__c t = newMortgageTier(a.Id);
        insert docItem(t.Id, 'Most recent W-2', 'Borrower', 'w-2');

        attachFile(a.Id, 'holiday_photo.txt', 'nothing to do with a mortgage');

        Test.startTest();
        TierDocumentScanner.ScanResult r = TierDocumentScanner.scan(a.Id);
        Test.stopTest();

        System.assertEquals(1, r.unrecognisedFiles.size(),
            'A file matching no requirement should be called out');
        System.assertEquals('holiday_photo.txt', r.unrecognisedFiles[0], 'Wrong file reported');
        System.assertEquals(1, r.files.size(), 'The file list should still hold it');
        System.assert(r.files[0].satisfies.isEmpty(), 'It satisfies nothing');
    }

    // ------------------------------------------------------------------
    // Legacy attachments
    // ------------------------------------------------------------------

    @isTest
    static void testLegacyAttachmentIsScanned() {
        Account a = newAccount();
        Tier__c t = newMortgageTier(a.Id);
        insert docItem(t.Id, 'Gift letter', 'Assets', 'gift letter');

        insert new Attachment(
            ParentId = a.Id,
            Name     = 'Gift_Letter.txt',
            Body     = Blob.valueOf('GIFT LETTER\nDonor: R. Whitfield\nAmount: 15,000.00\n')
        );

        Test.startTest();
        TierDocumentScanner.ScanResult r = TierDocumentScanner.scan(a.Id);
        Test.stopTest();

        System.assertEquals(1, r.filesFound, 'A legacy Attachment should be found');
        System.assertEquals(1, r.filesBodyRead, 'Its body should be decoded too');
        System.assertEquals(1, r.satisfiedNow, 'And it should satisfy the requirement');
    }

    // ------------------------------------------------------------------
    // Resolution and guard rails
    // ------------------------------------------------------------------

    @isTest
    static void testResolvesThroughTheGenericPointer() {
        Account a = newAccount();
        Account subject = new Account(Name = 'Points at me');
        insert subject;

        Tier__c t = new Tier__c(
            Name                 = 'Pointer mortgage tier',
            Related_Record_Id__c = String.valueOf(subject.Id),
            Program__c           = 'Mortgage',
            Next_Tier__c         = 'Verified Approval',
            Status__c            = 'In Progress'
        );
        insert t;
        insert docItem(t.Id, 'Most recent W-2', 'Borrower', 'w-2');

        attachFile(subject.Id, 'W2_2025.txt', 'FORM W-2 Wage and Tax Statement');

        Test.startTest();
        TierDocumentScanner.ScanResult r = TierDocumentScanner.scan(subject.Id);
        Test.stopTest();

        System.assertEquals(t.Id, r.tierId, 'The pointer should resolve to its tier');
        System.assertEquals(1, r.satisfiedNow, 'And its files should be scanned');
    }

    @isTest
    static void testScanningTheTierItselfSweepsTheAccount() {
        Account a = newAccount();
        Tier__c t = newMortgageTier(a.Id);
        insert docItem(t.Id, 'Most recent W-2', 'Borrower', 'w-2');

        // Dropped on the Account, scanned from the Tier record page.
        attachFile(a.Id, 'W2_2025.txt', 'FORM W-2 Wage and Tax Statement');

        Test.startTest();
        TierDocumentScanner.ScanResult r = TierDocumentScanner.scan(t.Id);
        Test.stopTest();

        System.assertEquals(1, r.filesFound,
            'Files on the tier subject should be found from the tier page');
        System.assertEquals(1, r.satisfiedNow, 'And should satisfy the requirement');
    }

    @isTest
    static void testNullRecordIdThrows() {
        Boolean threw = false;
        try {
            TierDocumentScanner.scan(null);
        } catch (AuraHandledException expected) {
            threw = true;
        }
        System.assert(threw, 'A null id should be rejected');
    }

    @isTest
    static void testRecordWithNoTierThrows() {
        Account a = newAccount();
        Boolean threw = false;
        try {
            TierDocumentScanner.scan(a.Id);
        } catch (AuraHandledException expected) {
            threw = true;
        }
        System.assert(threw,
            'Scanning a record with no checklist is a mistake worth surfacing, '
            + 'unlike the ring which renders an empty state');
    }

    @isTest
    static void testMortgageCategoriesBecomeTheThreeRings() {
        Account a = newAccount();
        Tier__c t = newMortgageTier(a.Id);
        insert new List<Tier_List_Item__c>{
            docItem(t.Id, 'Appraisal', 'Property', 'appraisal'),
            docItem(t.Id, 'Bank statement', 'Assets', 'bank statement'),
            docItem(t.Id, 'Most recent W-2', 'Borrower', 'w-2')
        };

        TierProgressController.TierProgress p =
            TierProgressController.getTierProgress(a.Id);

        System.assertEquals(3, p.rings.size(), 'One ring per mortgage category');
        System.assertEquals('Borrower', p.rings[0].key, 'Borrower is the outermost ring');
        System.assertEquals('Assets', p.rings[1].key, 'Assets is the middle ring');
        System.assertEquals('Property', p.rings[2].key, 'Property is the innermost ring');
    }

    @isTest
    static void testMortgageLadderIsEnforced() {
        Account a = newAccount();
        Boolean blocked = false;
        try {
            insert new Tier__c(
                Name = 'Wrong ladder', Account__c = a.Id,
                Program__c = 'Mortgage',
                Next_Tier__c = 'Platinum',
                Status__c = 'In Progress');
        } catch (DmlException expected) {
            blocked = true;
        }
        System.assert(blocked, 'A Partner level must not be selectable on a Mortgage tier');
    }
}
