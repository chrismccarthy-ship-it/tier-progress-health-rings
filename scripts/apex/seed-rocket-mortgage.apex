// ============================================================
// seed-rocket-mortgage.apex
// ------------------------------------------------------------
// Seeds a borrower working toward a Verified Approval, with a
// document checklist and some actual files attached, so the
// ring and the document scanner can both be demonstrated.
//
//   Borrower   Dana Whitfield
//              Prequalified -> Verified Approval
//              13 conditions across Borrower / Assets / Property
//
// Five files are attached. Three are text, so the scanner reads
// their contents and pulls figures out of them. Two are a PDF and
// a JPG, which Apex cannot decode, so they match on file name
// only and come back flagged for a human to confirm. Six
// conditions have no file at all.
//
// That mix is the point: the interesting output is not "80%
// done", it is the difference between a document that never
// arrived, one that arrived but cannot be read, and one that was
// read and came up short.
//
// Run with:
//   sf apex run --file scripts/apex/seed-rocket-mortgage.apex \
//       --target-org <your-org-alias>
//
// IDEMPOTENCY:
//   The Account, Contact and Tier are matched by name and reused.
//   Checklist items and the seeded files are deleted and recreated,
//   so re-running resets the demo to its "nothing scanned yet"
//   state. Only files this script created are removed — matched by
//   title AND by being linked to the seeded record.
// ============================================================

// Set this to false to leave the checklist untouched, so you can run the
// scan yourself from the Lightning page and watch it change.
Boolean RUN_SCAN_NOW = true;

// ---- Borrower -----------------------------------------------

Account household;
List<Account> existingAccounts = [SELECT Id, Name FROM Account WHERE Name = 'Dana Whitfield' LIMIT 1];
if (existingAccounts.isEmpty()) {
    household = new Account(Name = 'Dana Whitfield');
    insert household;
} else {
    household = existingAccounts[0];
}

Contact borrower;
List<Contact> existingContacts = [
    SELECT Id FROM Contact WHERE AccountId = :household.Id AND LastName = 'Whitfield' LIMIT 1
];
if (existingContacts.isEmpty()) {
    borrower = new Contact(FirstName = 'Dana', LastName = 'Whitfield', AccountId = household.Id);
    insert borrower;
} else {
    borrower = existingContacts[0];
}
System.debug('Borrower ready: ' + household.Id + ' / ' + borrower.Id);

// ---- The record the documents land on -----------------------
// A mortgage file normally hangs off the Case the borrower is emailing
// into. Some orgs carry packaged automation on Case creation that fails on
// an Apex insert, so this degrades to the Account rather than taking the
// whole seed down with it.

Id documentHost = household.Id;
String hostLabel = 'Account';

try {
    Case application = new Case(
        Subject     = 'Mortgage application - 30 year fixed, primary residence',
        Status      = 'New',
        Origin      = 'Email',
        AccountId   = household.Id,
        ContactId   = borrower.Id,
        Description = 'Purchase at 1180 Harbour Row. Prequalified 14 Nov. '
                    + 'Chasing documents for Verified Approval.'
    );
    Database.SaveResult sr = Database.insert(application, false);
    if (sr.isSuccess()) {
        documentHost = sr.getId();
        hostLabel = 'Case';
    } else {
        System.debug('Case could not be created, falling back to the Account. '
                     + 'First error: ' + sr.getErrors()[0].getMessage());
    }
} catch (Exception e) {
    System.debug('Case creation threw, falling back to the Account: ' + e.getMessage());
}
System.debug('Documents will hang off the ' + hostLabel + ': ' + documentHost);

// ---- Tier ---------------------------------------------------

String tierName = 'Dana Whitfield - Verified Approval';
Tier__c climb;
List<Tier__c> existingTiers = [SELECT Id FROM Tier__c WHERE Name = :tierName LIMIT 1];
if (existingTiers.isEmpty()) {
    climb = new Tier__c(Name = tierName);
} else {
    climb = new Tier__c(Id = existingTiers[0].Id);
}
climb.Account__c           = household.Id;
climb.Contact__c           = borrower.Id;
climb.Related_Record_Id__c = String.valueOf(documentHost);
climb.Program__c           = 'Mortgage';
climb.Current_Tier__c      = 'Prequalified';
climb.Next_Tier__c         = 'Verified Approval';
climb.Status__c            = 'In Progress';
climb.Target_Date__c       = Date.today().addDays(30);
upsert climb;
System.debug('Tier ready: ' + climb.Id);

// ---- Clear the previous run ---------------------------------

List<Tier_List_Item__c> staleItems = [SELECT Id FROM Tier_List_Item__c WHERE Tier__c = :climb.Id];
if (!staleItems.isEmpty()) {
    delete staleItems;
    System.debug('Removed ' + staleItems.size() + ' checklist item(s) from a previous run');
}

Set<String> seedTitles = new Set<String>{
    'PayStub_Nov2025', 'W2_2024', 'BankStatement_Oct2025',
    'PurchaseAgreement_Signed', 'DriversLicense_Front'
};

Set<Id> linkedDocIds = new Set<Id>();
for (ContentDocumentLink link : [
    SELECT ContentDocumentId FROM ContentDocumentLink WHERE LinkedEntityId = :documentHost
]) {
    linkedDocIds.add(link.ContentDocumentId);
}
if (!linkedDocIds.isEmpty()) {
    List<ContentDocument> staleFiles = [
        SELECT Id FROM ContentDocument WHERE Id IN :linkedDocIds AND Title IN :seedTitles
    ];
    if (!staleFiles.isEmpty()) {
        delete staleFiles;
        System.debug('Removed ' + staleFiles.size() + ' seeded file(s) from a previous run');
    }
}

// ---- Conditions ---------------------------------------------
// Weights reflect how much each one actually gates the approval. Income
// and the purchase agreement carry the most; a retirement statement that
// only corroborates reserves carries the least.

List<Tier_List_Item__c> conditions = new List<Tier_List_Item__c>{

    // ======================= BORROWER =======================

    new Tier_List_Item__c(
        Name = 'Photo identification', Tier__c = climb.Id,
        Category__c = 'Borrower', Sequence__c = 10, Weight__c = 1,
        Measure_Type__c = 'Checkbox', Completed__c = false,
        Document_Keywords__c = 'drivers license,driver license,passport,photo id',
        How_To_Complete__c = 'A photo of the front of a current licence or passport. '
            + 'Must still be in date at closing.'
    ),
    new Tier_List_Item__c(
        Name = 'Two most recent pay stubs', Tier__c = climb.Id,
        Category__c = 'Borrower', Sequence__c = 20, Weight__c = 2,
        Measure_Type__c = 'Checkbox', Completed__c = false,
        Document_Keywords__c = 'pay stub,paystub,earnings statement',
        How_To_Complete__c = 'Covering 30 consecutive days. Year-to-date figures have to be visible.'
    ),
    new Tier_List_Item__c(
        Name = 'Verified gross monthly income', Tier__c = climb.Id,
        Category__c = 'Borrower', Sequence__c = 30, Weight__c = 3,
        Measure_Type__c = 'Numeric', Target_Value__c = 7200, Unit__c = 'USD',
        Document_Keywords__c = 'pay stub,paystub,earnings statement',
        Extraction_Pattern__c = 'Gross pay[^0-9]{0,20}([0-9,]+(?:\\.[0-9]{2})?)',
        How_To_Complete__c = 'Read off the pay stub. Needs to support the debt-to-income '
            + 'the file was prequalified on.'
    ),
    new Tier_List_Item__c(
        Name = 'W-2 forms, last two years', Tier__c = climb.Id,
        Category__c = 'Borrower', Sequence__c = 40, Weight__c = 2,
        Measure_Type__c = 'Checkbox', Completed__c = false,
        Document_Keywords__c = 'w-2,w2,wage and tax statement',
        How_To_Complete__c = 'Both years. A self-employed borrower sends two years of returns instead.'
    ),
    new Tier_List_Item__c(
        Name = 'Verification of employment', Tier__c = climb.Id,
        Category__c = 'Borrower', Sequence__c = 50, Weight__c = 1,
        Measure_Type__c = 'Checkbox', Completed__c = false,
        Document_Keywords__c = 'verification of employment,employment verification,voe',
        How_To_Complete__c = 'We request this from the employer directly. Re-pulled within '
            + '10 days of closing.'
    ),

    // ======================== ASSETS ========================

    new Tier_List_Item__c(
        Name = 'Two months of bank statements', Tier__c = climb.Id,
        Category__c = 'Assets', Sequence__c = 60, Weight__c = 2,
        Measure_Type__c = 'Checkbox', Completed__c = false,
        Document_Keywords__c = 'bank statement,account statement',
        How_To_Complete__c = 'Every page, including the blank ones. Statements have to show '
            + 'the account number and the borrower name.'
    ),
    new Tier_List_Item__c(
        Name = 'Funds available to close', Tier__c = climb.Id,
        Category__c = 'Assets', Sequence__c = 70, Weight__c = 3,
        Measure_Type__c = 'Numeric', Target_Value__c = 42000, Unit__c = 'USD',
        Document_Keywords__c = 'bank statement,account statement',
        Extraction_Pattern__c = 'Ending balance[^0-9]{0,20}([0-9,]+(?:\\.[0-9]{2})?)',
        How_To_Complete__c = 'Down payment plus closing costs plus two months reserves. '
            + 'Any large deposit needs sourcing.'
    ),
    new Tier_List_Item__c(
        Name = 'Gift letter for down payment assistance', Tier__c = climb.Id,
        Category__c = 'Assets', Sequence__c = 80, Weight__c = 1,
        Measure_Type__c = 'Checkbox', Completed__c = false,
        Document_Keywords__c = 'gift letter,gift funds',
        How_To_Complete__c = 'Signed by the donor, stating the funds are a gift and not a loan. '
            + 'Needs the donor bank statement alongside it.'
    ),
    new Tier_List_Item__c(
        Name = 'Retirement account statement', Tier__c = climb.Id,
        Category__c = 'Assets', Sequence__c = 90, Weight__c = 1,
        Measure_Type__c = 'Checkbox', Completed__c = false,
        Document_Keywords__c = '401k,401(k),retirement account,ira statement',
        How_To_Complete__c = 'Only needed to corroborate reserves. 60% of the vested balance counts.'
    ),

    // ======================= PROPERTY =======================

    new Tier_List_Item__c(
        Name = 'Signed purchase agreement', Tier__c = climb.Id,
        Category__c = 'Property', Sequence__c = 100, Weight__c = 3,
        Measure_Type__c = 'Checkbox', Completed__c = false,
        Document_Keywords__c = 'purchase agreement,purchase contract,sales contract',
        How_To_Complete__c = 'Fully executed by both parties, with every addendum attached.'
    ),
    new Tier_List_Item__c(
        Name = 'Full interior appraisal', Tier__c = climb.Id,
        Category__c = 'Property', Sequence__c = 110, Weight__c = 2,
        Measure_Type__c = 'Checkbox', Completed__c = false,
        Document_Keywords__c = 'appraisal,uniform residential appraisal',
        How_To_Complete__c = 'Ordered through the appraisal management company. '
            + 'A value under the contract price reopens the whole file.'
    ),
    new Tier_List_Item__c(
        Name = 'Homeowners insurance binder', Tier__c = climb.Id,
        Category__c = 'Property', Sequence__c = 120, Weight__c = 2,
        Measure_Type__c = 'Checkbox', Completed__c = false,
        Document_Keywords__c = 'insurance binder,homeowners insurance,hazard insurance',
        How_To_Complete__c = 'Dwelling coverage at least the loan amount, with the lender '
            + 'named as mortgagee.'
    ),
    new Tier_List_Item__c(
        Name = 'Title commitment', Tier__c = climb.Id,
        Category__c = 'Property', Sequence__c = 130, Weight__c = 1,
        Measure_Type__c = 'Checkbox', Completed__c = false,
        Document_Keywords__c = 'title commitment,preliminary title,title report',
        How_To_Complete__c = 'From the closing agent. Any lien or easement has to be cleared first.'
    )
};

insert conditions;
System.debug('Inserted ' + conditions.size() + ' condition(s)');

// ---- The documents that have arrived ------------------------
// Text files, so the scanner reads their bodies and the extraction
// patterns above have something to match. The PDF and the JPG are
// deliberately unreadable in Apex: they are there to show what a
// name-only match looks like.

List<ContentVersion> arrivals = new List<ContentVersion>{

    new ContentVersion(
        Title = 'PayStub_Nov2025', PathOnClient = 'PayStub_Nov2025.txt',
        VersionData = Blob.valueOf(
            'HARBOUR LOGISTICS INC\n'
          + 'EARNINGS STATEMENT - Pay stub\n'
          + 'Employee: Dana Whitfield\n'
          + 'Period: 01 Nov 2025 - 15 Nov 2025\n'
          + '----------------------------------------\n'
          + 'Gross pay          7,450.00\n'
          + 'Federal withheld   1,166.40\n'
          + 'Net pay            5,402.11\n'
          + 'Gross pay YTD     81,950.00\n')
    ),

    new ContentVersion(
        Title = 'W2_2024', PathOnClient = 'W2_2024.txt',
        VersionData = Blob.valueOf(
            'FORM W-2 Wage and Tax Statement 2024\n'
          + 'Employer: Harbour Logistics Inc\n'
          + 'Employee: Dana Whitfield\n'
          + 'Box 1 Wages, tips, other compensation   88,400.00\n')
    ),

    // Reads cleanly, but the ending balance is 38,260.14 against a
    // 42,000 target. The scanner extracts it and the requirement still
    // comes back outstanding, which is the honest answer.
    new ContentVersion(
        Title = 'BankStatement_Oct2025', PathOnClient = 'BankStatement_Oct2025.txt',
        VersionData = Blob.valueOf(
            'FIRST COASTAL - BANK STATEMENT\n'
          + 'Account ending 4471 - Dana Whitfield\n'
          + 'Period: October 2025\n'
          + '----------------------------------------\n'
          + 'Opening balance   35,118.02\n'
          + 'Deposits           7,450.00\n'
          + 'Withdrawals        4,307.88\n'
          + 'Ending balance    38,260.14\n')
    ),

    new ContentVersion(
        Title = 'PurchaseAgreement_Signed', PathOnClient = 'PurchaseAgreement_Signed.pdf',
        VersionData = Blob.valueOf('Residential purchase agreement, 1180 Harbour Row. '
            + 'Stand-in for a real PDF: Apex cannot decode one.')
    ),

    new ContentVersion(
        Title = 'DriversLicense_Front', PathOnClient = 'DriversLicense_Front.jpg',
        VersionData = Blob.valueOf('Stand-in for a scanned drivers license image.')
    )
};

insert arrivals;

Set<Id> arrivalIds = new Set<Id>();
for (ContentVersion v : arrivals) {
    arrivalIds.add(v.Id);
}

List<ContentDocumentLink> links = new List<ContentDocumentLink>();
for (ContentVersion v : [
    SELECT ContentDocumentId FROM ContentVersion WHERE Id IN :arrivalIds
]) {
    links.add(new ContentDocumentLink(
        LinkedEntityId    = documentHost,
        ContentDocumentId = v.ContentDocumentId,
        ShareType         = 'V'
    ));
}
insert links;
System.debug('Attached ' + links.size() + ' file(s) to the ' + hostLabel);

// ---- Run the scan -------------------------------------------

System.debug('--------------------------------------------------');
if (!RUN_SCAN_NOW) {
    System.debug('Seeded with nothing scanned yet. Open the record and press');
    System.debug('"Scan attachments" on the Tier Document Checklist component.');
} else {
    TierDocumentScanner.ScanResult r = TierDocumentScanner.scan(documentHost);

    System.debug('Scanned ' + r.filesFound + ' file(s), read the body of ' + r.filesBodyRead);
    System.debug('Satisfied ' + r.satisfiedNow + ' of ' + r.requirementsTotal
                 + ' condition(s), ' + r.changedByThisScan + ' of them by this scan');
    System.debug('--------------------------------------------------');

    System.debug('STILL NEEDED:');
    for (TierDocumentScanner.RequirementResult m : r.missing) {
        String flag = m.manualOnly ? ' [person]' : (m.needsReview ? ' [check]' : '');
        System.debug('  - ' + m.category + ': ' + m.label + flag + ' -- ' + m.remaining);
        System.debug('      ' + m.notes);
    }

    System.debug('--------------------------------------------------');
    System.debug('RECEIVED:');
    for (TierDocumentScanner.RequirementResult s : r.satisfied) {
        System.debug('  + ' + s.category + ': ' + s.label
                     + (s.evidenceFileName == null ? '' : '  <- ' + s.evidenceFileName)
                     + (s.extractedValue == null ? '' : '  (read ' + s.extractedValue + ')'));
    }

    if (!r.unrecognisedFiles.isEmpty()) {
        System.debug('--------------------------------------------------');
        System.debug('ATTACHED BUT UNRECOGNISED: ' + String.join(r.unrecognisedFiles, ', '));
    }
}

// ---- What the ring will show --------------------------------
// Computed the way the LWC computes it, because the roll-ups behind
// Progress_Percent__c recalculate asynchronously.

Decimal totalWeight = 0;
Decimal earnedWeight = 0;
Integer outstanding = 0;
for (Tier_List_Item__c i : [
    SELECT Weight__c, Progress_Percent__c, Is_Complete__c
    FROM Tier_List_Item__c WHERE Tier__c = :climb.Id
]) {
    Decimal w = i.Weight__c == null ? 1 : i.Weight__c;
    totalWeight  += w;
    earnedWeight += w * i.Progress_Percent__c / 100;
    if (!i.Is_Complete__c) {
        outstanding++;
    }
}

System.debug('--------------------------------------------------');
System.debug('Mortgage: Prequalified -> Verified Approval   ring '
             + (totalWeight > 0 ? (earnedWeight / totalWeight * 100).setScale(1) : 0)
             + '%   outstanding ' + outstanding);
System.debug('Open the ' + hostLabel + ' record page to see the ring and the checklist.');
System.debug('Re-run this script to reset the demo.');
System.debug('--------------------------------------------------');
