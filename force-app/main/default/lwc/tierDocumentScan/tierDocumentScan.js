import { LightningElement, api } from 'lwc';
import { ShowToastEvent } from 'lightning/platformShowToastEvent';
import scanAttachments from '@salesforce/apex/TierDocumentScanner.scan';

/**
 * Runs TierDocumentScanner against the record this sits on and shows what
 * came back: what the files satisfied, and what is still outstanding.
 *
 * Deliberately button-driven rather than wired. The Apex writes to
 * Tier_List_Item__c, so it cannot be cacheable, and a scan that fired on
 * every page load would tick requirements behind the user's back.
 */
export default class TierDocumentScan extends LightningElement {
    @api recordId;

    result;
    loading = false;
    errorMessage;
    showSatisfied = false;

    get hasRun() {
        return this.result !== undefined && this.result !== null;
    }

    /** The one-line explanation, shown only before the first scan. */
    get showIntro() {
        return !this.hasRun && !this.loading && !this.errorMessage;
    }

    get missing() {
        return (this.result && this.result.missing) || [];
    }

    get satisfied() {
        return (this.result && this.result.satisfied) || [];
    }

    get hasMissing() {
        return this.missing.length > 0;
    }

    get hasSatisfied() {
        return this.satisfied.length > 0;
    }

    get allSatisfied() {
        return this.hasRun && !this.hasMissing && this.result.requirementsTotal > 0;
    }

    get unrecognised() {
        return (this.result && this.result.unrecognisedFiles) || [];
    }

    get hasUnrecognised() {
        return this.unrecognised.length > 0;
    }

    get buttonLabel() {
        return this.hasRun ? 'Scan again' : 'Scan attachments';
    }

    get satisfiedToggleLabel() {
        return `${this.showSatisfied ? 'Hide' : 'Show'} the ${this.satisfied.length} already received`;
    }

    /**
     * The headline. Written to be readable out loud, because the first thing
     * anyone does with this is tell the borrower what is left.
     */
    get summary() {
        if (!this.hasRun) {
            return null;
        }
        const r = this.result;
        const files = r.filesFound === 1 ? '1 file' : `${r.filesFound} files`;
        const read =
            r.filesFound > 0 && r.filesBodyRead < r.filesFound
                ? ` (${r.filesBodyRead} readable, ${r.filesFound - r.filesBodyRead} matched on name only)`
                : '';
        const outstanding = this.missing.length;
        const tail =
            outstanding === 0
                ? 'nothing outstanding'
                : `${outstanding} still outstanding of ${r.requirementsTotal}`;
        return `${files}${read} · ${tail}`;
    }

    get changedNote() {
        if (!this.hasRun || !this.result.changedByThisScan) {
            return null;
        }
        const n = this.result.changedByThisScan;
        return n === 1
            ? 'This scan satisfied 1 requirement.'
            : `This scan satisfied ${n} requirements.`;
    }

    /** Missing rows decorated for display, so the template stays declarative. */
    get missingRows() {
        return this.missing.map((item) => ({
            ...item,
            key: item.itemId,
            badge: item.manualOnly ? 'Needs a person' : item.needsReview ? 'Check this' : null,
            badgeClass: item.manualOnly ? 'tds-badge tds-badge_manual' : 'tds-badge tds-badge_review',
            hasEvidence: Boolean(item.evidenceFileName)
        }));
    }

    get satisfiedRows() {
        return this.satisfied.map((item) => ({
            ...item,
            key: item.itemId,
            badge: item.needsReview ? 'Confirm' : null,
            hasEvidence: Boolean(item.evidenceFileName)
        }));
    }

    handleToggleSatisfied() {
        this.showSatisfied = !this.showSatisfied;
    }

    async handleScan() {
        this.loading = true;
        this.errorMessage = undefined;
        try {
            this.result = await scanAttachments({ recordId: this.recordId });
            if (this.result.changedByThisScan > 0) {
                this.dispatchEvent(
                    new ShowToastEvent({
                        title: 'Checklist updated',
                        message: this.changedNote,
                        variant: 'success'
                    })
                );
            }
        } catch (error) {
            this.result = undefined;
            this.errorMessage =
                error?.body?.message || error?.message || 'The scan could not be run.';
        } finally {
            this.loading = false;
        }
    }
}
