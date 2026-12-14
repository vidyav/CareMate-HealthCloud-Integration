import { LightningElement, api, wire } from 'lwc';
import { getRecord, getFieldValue } from 'lightning/uiRecordApi';
import { getObjectInfo, getPicklistValues } from 'lightning/uiObjectInfoApi';

import OBJECT_INFO from '@salesforce/schema/ClinicalServiceRequest';
import STATUS_FIELD from '@salesforce/schema/ClinicalServiceRequest.Scheduling_Status__c';

const EXCEPTION_STATUSES = [
    'cancelled',
    'canceled',
    'on hold',
    'on_hold',
    'snoozed',
    'declined'
];

export default class ReadOnlySchedulingPath extends LightningElement {
    @api recordId;
    recordTypeId;
    currentStep;
    currentStepLabel;
    steps = [];

    get isException() {
        if (!this.currentStep) return false;
        return EXCEPTION_STATUSES.includes(this.currentStep.toLowerCase().trim());
    }

    @wire(getRecord, { recordId: '$recordId', fields: [STATUS_FIELD] })
    wiredRecord({ data, error }) {
        if (data) {
            this.recordTypeId = data.recordTypeId;
            this.currentStep = getFieldValue(data, STATUS_FIELD);
            this.currentStepLabel = data.fields?.Scheduling_Status__c?.displayValue || this.currentStep;
        } else if (error) {
            console.error('Error loading record:', error);
        }
    }

    @wire(getObjectInfo, { objectApiName: OBJECT_INFO })
    wiredObjectInfo({ data }) {
        if (data && !this.recordTypeId) {
            this.recordTypeId = data.defaultRecordTypeId;
        }
    }

    @wire(getPicklistValues, { recordTypeId: '$recordTypeId', fieldApiName: STATUS_FIELD })
    wiredPicklistValues({ data, error }) {
        if (data) {
            this.steps = data.values
                .filter(item => {
                    const val = (item.value || '').toLowerCase().trim();
                    const lbl = (item.label || '').toLowerCase().trim();
                    return !EXCEPTION_STATUSES.includes(val) && !EXCEPTION_STATUSES.includes(lbl);
                })
                .map(item => ({
                    label: item.label,
                    value: item.value
                }));
        } else if (error) {
            console.error('Error loading picklist values:', error);
        }
    }
}