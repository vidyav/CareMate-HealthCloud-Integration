public with sharing class CareMateAppointmentNotifier {

    private static final Integer CALLOUT_TIMEOUT_MS = 15000;

    public class NotificationRequest {
        @InvocableVariable(required=true label='Service Appointment ID')
        public Id serviceAppointmentId;

        @InvocableVariable(required=true label='Event Type (BOOKED / RESCHEDULED / CANCELLED)')
        public String eventType;
    }

    public class NotificationResponse {
        @InvocableVariable(label='HTTP Status Code')
        public Integer statusCode;

        @InvocableVariable(label='Payload Sent')
        public String payloadSent;

        @InvocableVariable(label='Response Body')
        public String responseBody;
    }

    @TestVisible private static String testSecretOverride;

    @InvocableMethod(
        label='Notify CareMate Portal of Appointment'
        description='Sends full IAM appointment, doctor name, HAPI EHR references, facility, and patient details to CareMate_Webhook.'
        callout=true
    )
    public static List<NotificationResponse> sendAppointmentNotification(List<NotificationRequest> requests) {
        List<NotificationResponse> responses = new List<NotificationResponse>();
        Set<Id> saIds = new Set<Id>();
        Map<Id, String> eventTypeMap = new Map<Id, String>();

        for (NotificationRequest req : requests) {
            if (req.serviceAppointmentId != null) {
                saIds.add(req.serviceAppointmentId);
                eventTypeMap.put(req.serviceAppointmentId, req.eventType);
            }
        }
        if (saIds.isEmpty()) return responses;

        String secret = getSecret();

        Map<Id, ServiceAppointment> apptMap = new Map<Id, ServiceAppointment>([
            SELECT Id, AppointmentNumber, Status, Subject,
                   SchedStartTime, SchedEndTime,
                   EarliestStartTime, DueDate,
                   ParentRecordId,
                   FHIR_Appointment_Id__c, SourceSystemIdentifier,
                   Practitioner_Display__c, Location_Display__c,
                   AccountId, Account.Name, Account.PersonEmail,
                   Account.FHIR_Patient_ID__c,
                   WorkTypeId, WorkType.Name,
                   EngagementChannelType.Name,
                   ServiceTerritoryId, ServiceTerritory.Name
            FROM ServiceAppointment
            WHERE Id IN :saIds
        ]);

        Set<Id> parentCaseIds = new Set<Id>();
        Set<Id> accountIds = new Set<Id>();
        Set<Id> territoryIds = new Set<Id>();
        for (ServiceAppointment sa : apptMap.values()) {
            if (sa.ParentRecordId != null && sa.ParentRecordId.getSObjectType() == Case.SObjectType) {
                parentCaseIds.add(sa.ParentRecordId);
            }
            if (sa.AccountId != null) {
                accountIds.add(sa.AccountId);
            }
            if (sa.ServiceTerritoryId != null) {
                territoryIds.add(sa.ServiceTerritoryId);
            }
        }

        // 1. Query ClinicalServiceRequest linked to Patient Account
        Map<Id, ClinicalServiceRequest> csrByPatient = new Map<Id, ClinicalServiceRequest>();
        if (!accountIds.isEmpty()) {
            for (ClinicalServiceRequest csr : [
                SELECT Id, PatientId, Name, FHIR_ServiceRequest_Id__c, Priority,
                       Appointment_Ref__c, Appointment_Start__c, Preferred_Practitioner_Ref__c,
                       Scheduling_Status__c
                FROM ClinicalServiceRequest
                WHERE PatientId IN :accountIds
                ORDER BY LastModifiedDate DESC
            ]) {
                if (!csrByPatient.containsKey(csr.PatientId)) {
                    csrByPatient.put(csr.PatientId, csr);
                }
            }
        }

        // 2. Fallback Case queries
        Map<Id, Case> caseById = new Map<Id, Case>();
        if (!parentCaseIds.isEmpty()) {
            caseById = new Map<Id, Case>([
                SELECT Id, CaseNumber, Priority, Status, Subject
                FROM Case
                WHERE Id IN :parentCaseIds
            ]);
        }

        Map<Id, Case> latestCaseByAccount = new Map<Id, Case>();
        if (!accountIds.isEmpty()) {
            for (Case c : [
                SELECT Id, AccountId, CaseNumber, Priority, Status, Subject
                FROM Case
                WHERE AccountId IN :accountIds
                ORDER BY CreatedDate DESC
            ]) {
                if (!latestCaseByAccount.containsKey(c.AccountId)) {
                    latestCaseByAccount.put(c.AccountId, c);
                }
            }
        }

        // 3. Primary clinical lookup: CarePractnFacilityAppt (HAPI Practitioner & Location IDs + Names)
        Map<Id, CarePractnFacilityAppt> clinicalMap = new Map<Id, CarePractnFacilityAppt>();
        for (CarePractnFacilityAppt cpfa : [
            SELECT Id, ServiceAppointmentId,
                   HealthcarePractitionerFacility.External_ID__c,
                   HealthcarePractitionerFacility.SourceSystemIdentifier,
                   HealthcarePractitionerFacility.PractitionerId,
                   HealthcarePractitionerFacility.Practitioner.Name,
                   HealthcarePractitionerFacility.HealthcareFacilityId,
                   HealthcarePractitionerFacility.HealthcareFacility.Name,
                   HealthcarePractitionerFacility.HealthcareFacility.SourceSystemIdentifier
            FROM CarePractnFacilityAppt
            WHERE ServiceAppointmentId IN :saIds
        ]) {
            clinicalMap.put(cpfa.ServiceAppointmentId, cpfa);
        }

        // 4. Fallback clinical lookup: AssignedResource (IAM ServiceResource.External_ID__c & Name)
        Map<Id, AssignedResource> assignedResourceMap = new Map<Id, AssignedResource>();
        for (AssignedResource ar : [
            SELECT ServiceAppointmentId, ServiceResourceId,
                   ServiceResource.Name, ServiceResource.External_ID__c
            FROM AssignedResource
            WHERE ServiceAppointmentId IN :saIds
        ]) {
            if (!assignedResourceMap.containsKey(ar.ServiceAppointmentId)) {
                assignedResourceMap.put(ar.ServiceAppointmentId, ar);
            }
        }

        // 5. Fallback lookup by ServiceTerritoryId (for real-time UI bookings before CPFA/AR commit)
        Map<Id, HealthcarePractitionerFacility> hpfByTerritory = new Map<Id, HealthcarePractitionerFacility>();
        if (!territoryIds.isEmpty()) {
            for (HealthcarePractitionerFacility hpf : [
                SELECT Id, External_ID__c, SourceSystemIdentifier,
                       PractitionerId, Practitioner.Name,
                       HealthcareFacilityId, HealthcareFacility.Name,
                       HealthcareFacility.SourceSystemIdentifier,
                       ServiceTerritoryMember.ServiceTerritoryId
                FROM HealthcarePractitionerFacility
                WHERE ServiceTerritoryMember.ServiceTerritoryId IN :territoryIds
                  AND IsActive = true
                ORDER BY External_ID__c DESC NULLS LAST, LastModifiedDate DESC
            ]) {
                Id tId = hpf.ServiceTerritoryMember.ServiceTerritoryId;
                if (tId != null && !hpfByTerritory.containsKey(tId)) {
                    hpfByTerritory.put(tId, hpf);
                }
            }
        }

        Http http = new Http();
        for (NotificationRequest reqItem : requests) {
            NotificationResponse out = new NotificationResponse();
            ServiceAppointment sa = apptMap.get(reqItem.serviceAppointmentId);
            if (sa == null) {
                responses.add(out);
                continue;
            }

            ClinicalServiceRequest csr = csrByPatient.get(sa.AccountId);
            Case refCase = (sa.ParentRecordId != null && caseById.containsKey(sa.ParentRecordId))
                ? caseById.get(sa.ParentRecordId)
                : latestCaseByAccount.get(sa.AccountId);

            CarePractnFacilityAppt cpfa = clinicalMap.get(sa.Id);
            AssignedResource ar = assignedResourceMap.get(sa.Id);

            String practitionerName = null;
            String facilityName = null;
            String practitionerRef = null;
            String locationRef = null;

            // Resolve HAPI Practitioner ID, HAPI Location ID, and Display Names from HealthcarePractitionerFacility
            if (cpfa != null && cpfa.HealthcarePractitionerFacility != null) {
                HealthcarePractitionerFacility hpf = cpfa.HealthcarePractitionerFacility;
                if (hpf.Practitioner != null) {
                    practitionerName = hpf.Practitioner.Name;
                }
                if (String.isNotBlank(hpf.External_ID__c)) {
                    practitionerRef = hpf.External_ID__c;
                } else if (String.isNotBlank(hpf.SourceSystemIdentifier)) {
                    practitionerRef = hpf.SourceSystemIdentifier;
                } else if (hpf.PractitionerId != null) {
                    practitionerRef = String.valueOf(hpf.PractitionerId);
                }

                if (hpf.HealthcareFacility != null) {
                    facilityName = hpf.HealthcareFacility.Name;
                    if (String.isNotBlank(hpf.HealthcareFacility.SourceSystemIdentifier)) {
                        locationRef = hpf.HealthcareFacility.SourceSystemIdentifier;
                    }
                }
                if (String.isBlank(locationRef) && hpf.HealthcareFacilityId != null) {
                    locationRef = String.valueOf(hpf.HealthcareFacilityId);
                }
            }

            // Fallback to AssignedResource (ServiceResource.External_ID__c & Name)
            if (ar != null && ar.ServiceResource != null) {
                if (String.isBlank(practitionerName)) {
                    practitionerName = ar.ServiceResource.Name;
                }
                if (String.isBlank(practitionerRef)) {
                    practitionerRef = String.isNotBlank(ar.ServiceResource.External_ID__c)
                        ? ar.ServiceResource.External_ID__c
                        : String.valueOf(ar.ServiceResourceId);
                }
            }

            // Fallback to HealthcarePractitionerFacility via ServiceTerritoryId (handles async CPFA/AR commit timing)
            if ((String.isBlank(practitionerRef) || String.isBlank(locationRef)) && sa.ServiceTerritoryId != null) {
                HealthcarePractitionerFacility fallbackHpf = hpfByTerritory.get(sa.ServiceTerritoryId);
                if (fallbackHpf != null) {
                    if (String.isBlank(practitionerRef)) {
                        practitionerRef = String.isNotBlank(fallbackHpf.External_ID__c)
                            ? fallbackHpf.External_ID__c
                            : fallbackHpf.SourceSystemIdentifier;
                    }
                    if (String.isBlank(practitionerName) && fallbackHpf.Practitioner != null) {
                        practitionerName = fallbackHpf.Practitioner.Name;
                    }
                    if (String.isBlank(locationRef) && fallbackHpf.HealthcareFacility != null) {
                        locationRef = fallbackHpf.HealthcareFacility.SourceSystemIdentifier;
                    }
                    if (String.isBlank(facilityName) && fallbackHpf.HealthcareFacility != null) {
                        facilityName = fallbackHpf.HealthcareFacility.Name;
                    }
                }
            }

            if (String.isBlank(practitionerRef) && csr != null && String.isNotBlank(csr.Preferred_Practitioner_Ref__c)) {
                practitionerRef = csr.Preferred_Practitioner_Ref__c;
            }

            // Display & Territory fallbacks from ServiceAppointment
            if (String.isBlank(practitionerName) && String.isNotBlank(sa.Practitioner_Display__c)) {
                practitionerName = sa.Practitioner_Display__c;
            }
            if (String.isBlank(practitionerName) && String.isNotBlank(sa.Subject)) {
                practitionerName = sa.Subject;
            }
            if (String.isBlank(practitionerName) && csr != null && String.isNotBlank(csr.Preferred_Practitioner_Ref__c)) {
                practitionerName = csr.Preferred_Practitioner_Ref__c;
            }
            if (String.isBlank(facilityName) && String.isNotBlank(sa.Location_Display__c)) {
                facilityName = sa.Location_Display__c;
            }
            if (String.isBlank(facilityName) && sa.ServiceTerritory != null) {
                facilityName = sa.ServiceTerritory.Name;
            }
            if (String.isBlank(locationRef) && sa.ServiceTerritoryId != null) {
                locationRef = String.valueOf(sa.ServiceTerritoryId);
            }

            // Resolve HAPI Slot ID from ServiceAppointment
            String slotRef = String.isNotBlank(sa.SourceSystemIdentifier)
                ? sa.SourceSystemIdentifier
                : sa.FHIR_Appointment_Id__c;

            Long epochSeconds = Datetime.now().getTime() / 1000L;
            String ts = String.valueOf(epochSeconds);
            String evtType = eventTypeMap.get(sa.Id);

            String schedulingStatus;
            if (evtType == 'CANCELLED' || sa.Status == 'Canceled') {
                schedulingStatus = 'Canceled';
            } else if (csr != null && String.isNotBlank(csr.Scheduling_Status__c)) {
                schedulingStatus = csr.Scheduling_Status__c;
            } else {
                schedulingStatus = 'Booked';
            }

            String referralRef;
            if (csr != null && String.isNotBlank(csr.FHIR_ServiceRequest_Id__c)) {
                referralRef = csr.FHIR_ServiceRequest_Id__c;
            } else if (refCase != null && String.isNotBlank(refCase.CaseNumber)) {
                referralRef = refCase.CaseNumber;
            } else {
                referralRef = sa.AppointmentNumber;
            }

            String patientRef = (sa.Account != null && String.isNotBlank(sa.Account.FHIR_Patient_ID__c))
                ? sa.Account.FHIR_Patient_ID__c
                : String.valueOf(sa.AccountId);

            String priority = 'routine';
            if (csr != null && String.isNotBlank(csr.Priority)) {
                priority = csr.Priority.toLowerCase();
            } else if (refCase != null && String.isNotBlank(refCase.Priority)) {
                priority = refCase.Priority.toLowerCase();
            }

            String specialtyDisplay = sa.WorkType != null ? sa.WorkType.Name : 'General';
            String specialtyCode = specialtyDisplay.toUpperCase().replaceAll('[^A-Z0-9]+', '_');

            Datetime rawStart = sa.EarliestStartTime != null ? sa.EarliestStartTime : sa.SchedStartTime;
            if (rawStart == null) {
                rawStart = Datetime.now();
            }
            Datetime rawEnd = sa.DueDate != null ? sa.DueDate : sa.SchedEndTime;
            if (rawEnd == null) {
                rawEnd = rawStart.addDays(7);
            }

            String windowStart = rawStart.formatGmt('yyyy-MM-dd');
            String windowEnd   = rawEnd.formatGmt('yyyy-MM-dd');
            String apptStart   = sa.SchedStartTime != null
                ? sa.SchedStartTime.formatGmt('yyyy-MM-dd\'T\'HH:mm:ss\'Z\'')
                : null;
            String apptEnd     = sa.SchedEndTime != null
                ? sa.SchedEndTime.formatGmt('yyyy-MM-dd\'T\'HH:mm:ss\'Z\'')
                : null;

            String eventId = referralRef + ':' + schedulingStatus + ':' + ts;

            Map<String, Object> payload = new Map<String, Object>{
                // ------------------------------------------------------------------
                // 1. CareMate Required Webhook Fields (Schema Validation & Referral Sync)
                // ------------------------------------------------------------------
                'event_id'                   => eventId,
                'occurred_at'                => epochSeconds,
                'referral_ref'               => referralRef,
                'patient_ref'                => patientRef,
                'scheduling_status'          => schedulingStatus,
                'priority'                   => priority,
                'specialty_code'             => specialtyCode,
                'specialty_display'          => specialtyDisplay,
                'window_start'               => windowStart,
                'window_end'                 => windowEnd,
                'appointment_ref'            => sa.AppointmentNumber,
                'appointment_start'          => apptStart,
                'preferred_practitioner_ref' => String.isNotBlank(practitionerRef) ? practitionerRef : practitionerName,
                'escalation_reason'          => null,
                'banner_seen_at'             => null,
                'escalated_at'               => null,
                'snooze_until'               => null,
                'reopen_reason'              => null,

                // ------------------------------------------------------------------
                // 2. Doctor Name, HAPI EHR References & Additional Appointment Details
                // ------------------------------------------------------------------
                'practitioner_name'          => practitionerName,
                'practitioner_ref'           => practitionerRef,
                'location_ref'               => locationRef,
                'slot_ref'                   => slotRef,
                'event_type'                 => evtType,
                'appointment_id'             => sa.Id,
                'appointment_status'         => sa.Status,
                'appointment_end'            => apptEnd,
                'facility_name'              => facilityName,
                'channel'                    => sa.EngagementChannelType != null ? sa.EngagementChannelType.Name : null,
                'patient_account_id'         => sa.AccountId,
                'patient_name'               => sa.Account != null ? sa.Account.Name : null,
                'patient_email'              => sa.Account != null ? sa.Account.PersonEmail : null
            };

            String serializedBody = JSON.serialize(payload);
            out.payloadSent = serializedBody;

            String signingInput = ts + '.' + serializedBody;
            Blob mac = Crypto.generateMac('hmacSHA256', Blob.valueOf(signingInput), Blob.valueOf(secret));
            String signature = 'v1=' + EncodingUtil.convertToHex(mac).toLowerCase();

            HttpRequest req = new HttpRequest();
            req.setEndpoint('callout:CareMate_Webhook');
            req.setMethod('POST');
            req.setHeader('Content-Type', 'application/json');
            req.setHeader('X-CareMate-Event-Id', eventId);
            req.setHeader('X-CareMate-Timestamp', ts);
            req.setHeader('X-CareMate-Signature', signature);
            req.setBody(serializedBody);
            req.setTimeout(CALLOUT_TIMEOUT_MS);

            HttpResponse res = http.send(req);
            out.statusCode = res.getStatusCode();
            out.responseBody = res.getBody();
            responses.add(out);

            if (out.statusCode < 200 || out.statusCode >= 300) {
                System.debug(LoggingLevel.ERROR, 'CareMate Webhook Failed (' + out.statusCode + '): ' + out.responseBody);
            }
        }
        return responses;
    }

    private static String getSecret() {
        if (Test.isRunningTest() && String.isNotBlank(testSecretOverride)) {
            return testSecretOverride.trim();
        }
        CareMate_Integration_Secret__mdt cfg = CareMate_Integration_Secret__mdt.getInstance('CareMate_Webhook');
        if (cfg == null || String.isBlank(cfg.Secret_Key__c)) {
            throw new CalloutException('CareMate webhook secret is not configured in CareMate_Integration_Secret__mdt.');
        }
        return cfg.Secret_Key__c.trim();
    }
}