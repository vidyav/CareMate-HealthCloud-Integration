/**
 * Finds all ClinicalServiceRequest records in AWAITING_SCHEDULING status and
 * publishes one CareMate_Referral_Event__e platform event per record.
 *
 * Three ways to run it:
 *   1. On demand (small volumes):
 *        CSRAwaitingSchedulingPublisherForInitial.publishAwaitingScheduling();
 *   2. As a batch (large volumes):
 *        Database.executeBatch(new CSRAwaitingSchedulingPublisherForInitial(), 200);
 *   3. On a schedule (e.g. every hour):
 *        System.schedule('CSR Awaiting Scheduling Publisher',
 *                        '0 0 * * * ?', new CSRAwaitingSchedulingPublisherForInitial());
 */
public with sharing class CSRAwaitingSchedulingPublisherForInitial
        implements Database.Batchable<SObject>, Schedulable {

    public static final String STATUS_AWAITING = 'AWAITING_SCHEDULING';

    // ---------------------------------------------------------------
    // Schedulable
    // ---------------------------------------------------------------
    public void execute(SchedulableContext sc) {
        Database.executeBatch(new CSRAwaitingSchedulingPublisherForInitial(), 200);
    }

    // ---------------------------------------------------------------
    // Batchable
    // ---------------------------------------------------------------
    public Database.QueryLocator start(Database.BatchableContext bc) {
        return Database.getQueryLocator([
            SELECT Id, Name,  Patient.FHIR_Patient_ID__c,
                   Appointment_Ref__c, Appointment_Start__c, Banner_Seen_At__c,
                   Escalated_At__c, Escalation_Reason__c, 
                   Preferred_Practitioner_Ref__c, Priority, FHIR_ServiceRequest_Id__c,
                   Reopen_Reason__c, Scheduling_Status__c, 
                   Snooze_Until__c, Specialty_Code__c, Specialty_Display__c,
                   Window_End__c, Window_Start__c
            FROM ClinicalServiceRequest
            WHERE Scheduling_Status__c = :STATUS_AWAITING
            ORDER BY CreatedDate DESC
        ]);
    }

    public void execute(Database.BatchableContext bc, List<SObject> scope) {
        publishEvents((List<ClinicalServiceRequest>) scope);
    }

    public void finish(Database.BatchableContext bc) {
        // Optional: send a notification / log completion
    }

    // ---------------------------------------------------------------
    // Synchronous entry point (use for small data volumes)
    // ---------------------------------------------------------------
    public static List<Database.SaveResult> publishAwaitingScheduling() {
        List<ClinicalServiceRequest> csrs = [
            SELECT Id, Name,  Patient.FHIR_Patient_ID__c,
                   Appointment_Ref__c, Appointment_Start__c, Banner_Seen_At__c,
                   Escalated_At__c, Escalation_Reason__c, 
                   Preferred_Practitioner_Ref__c, Priority, FHIR_ServiceRequest_Id__c,
                   Reopen_Reason__c, Scheduling_Status__c, 
                   Snooze_Until__c, Specialty_Code__c, Specialty_Display__c,
                   Window_End__c, Window_Start__c
            FROM ClinicalServiceRequest
            WHERE Scheduling_Status__c = :STATUS_AWAITING
            ORDER BY CreatedDate DESC LIMIT 1
             ];
        return publishEvents(csrs);
    }

    // ---------------------------------------------------------------
    // Core logic: build and publish the platform events
    // ---------------------------------------------------------------
    public static List<Database.SaveResult> publishEvents(List<ClinicalServiceRequest> csrs) {
        List<Database.SaveResult> results = new List<Database.SaveResult>();
        if (csrs == null || csrs.isEmpty()) {
            return results;
        }

        List<CareMate_Referral_Event__e> events = new List<CareMate_Referral_Event__e>();
        for (ClinicalServiceRequest csr : csrs) {
            events.add(buildEvent(csr));
        }

        results = EventBus.publish(events);

        for (Integer i = 0; i < results.size(); i++) {
            Database.SaveResult sr = results[i];
            if (!sr.isSuccess()) {
                for (Database.Error err : sr.getErrors()) {
                    System.debug(LoggingLevel.ERROR,
                        'Failed to publish event for CSR ' + csrs[i].Id + ': '
                        + err.getStatusCode() + ' - ' + err.getMessage());
                }
            }
        }
        return results;
    }

    @TestVisible
    private static CareMate_Referral_Event__e buildEvent(ClinicalServiceRequest csr) {
        return new CareMate_Referral_Event__e(
            Appointment_Ref__c            = csr.Appointment_Ref__c,
            Appointment_Start__c          = csr.Appointment_Start__c,
            Banner_Seen_At__c             = csr.Banner_Seen_At__c,
            Escalated_At__c               = csr.Escalated_At__c,
            Escalation_Reason__c          = csr.Escalation_Reason__c,
            Patient_Ref__c                = csr.Patient?.FHIR_Patient_ID__c,
            Preferred_Practitioner_Ref__c = csr.Preferred_Practitioner_Ref__c,
            Priority__c                   = csr.priority,
            Referral_Ref__c               = csr.FHIR_ServiceRequest_Id__c,
            Reopen_Reason__c              = csr.Reopen_Reason__c,
            Scheduling_Status__c          = csr.Scheduling_Status__c,
            Snooze_Until__c               = csr.Snooze_Until__c,
            Specialty_Code__c             = csr.Specialty_Code__c,
            Specialty_Display__c          = csr.Specialty_Display__c,
            Window_End__c                 = csr.Window_End__c,
            Window_Start__c               = csr.Window_Start__c
        );
    }
}