@RestResource(urlMapping='/caremate/v1/*')
global with sharing class CareMateGateway { 
@HttpGet
    global static void getReferralById() {
        RestRequest req = RestContext.request;
        RestResponse res = RestContext.response;
        res.addHeader('Content-Type', 'application/json');

        // Extract the {id} segment from /services/apexrest/referrals/{id}
        String requestUri = req.requestURI;
        String serviceRequestId = requestUri.substring(requestUri.lastIndexOf('/') + 1);

        if (String.isBlank(serviceRequestId) || serviceRequestId.equalsIgnoreCase('referrals')) {
            res.statusCode = 400;
            res.responseBody = Blob.valueOf(JSON.serialize(
                new ErrorResponse('Bad Request', 'Missing FHIR ServiceRequest ID in URL path.')
            ));
            return;
        }

        try {
            // Query ClinicalServiceRequest using the FHIR ServiceRequest ID
            // Adjust field API names to match your org's exact CSR schema
            List<ClinicalServiceRequest> csrRecords = [
                SELECT Id,
                       FHIR_ServiceRequest_Id__c,
                       Patient.FHIR_Patient_Id__c,
                       Specialty_Code__c,
                       Specialty_Display__c,
                       Priority,
                       Window_Start__c,
                       Window_End__c,
                       Preferred_Practitioner_Ref__c,
                       Scheduling_Status__c,
                       Banner_Seen_At__c,
                       Appointment_Ref__c,
                       Appointment_Start__c,
                       LastModifiedDate
                FROM ClinicalServiceRequest
                WHERE FHIR_ServiceRequest_Id__c = :serviceRequestId
                LIMIT 1
            ];

            if (csrRecords.isEmpty()) {
                res.statusCode = 404;
                res.responseBody = Blob.valueOf(JSON.serialize(
                    new ErrorResponse('Not Found', 'No CSR record found for ServiceRequest ID: ' + serviceRequestId)
                ));
                return;
            }

            ClinicalServiceRequest csr = csrRecords[0];

            // Map CSR fields to a clean JSON payload
            ReferralResponse payload = new ReferralResponse();
            payload.referral_ref = csr.FHIR_ServiceRequest_Id__c;
            payload.patient_ref = csr.Patient.FHIR_Patient_Id__c;
            payload.specialty_code = csr.Specialty_Code__c;
            payload.specialty_display = csr.Specialty_Display__c;
            payload.priority = csr.Priority;
            payload.window_start = csr.Window_Start__c;
            payload.window_end = csr.Window_End__c;
            payload.preferred_practitioner_ref = csr.Preferred_Practitioner_Ref__c;
            payload.scheduling_status = csr.Scheduling_Status__c;
            payload.banner_seen_at = csr.Banner_Seen_At__c;
            payload.appointment_ref = csr.Appointment_Ref__c;
            payload.appointment_start = csr.Appointment_Start__c;
            payload.sf_updated_at = csr.LastModifiedDate;

            res.statusCode = 200;
            res.responseBody = Blob.valueOf(JSON.serializePretty(payload));

        } catch (Exception ex) {
            res.statusCode = 500;
            res.responseBody = Blob.valueOf(JSON.serialize(
                new ErrorResponse('Internal Server Error', ex.getMessage())
            ));
        }
    }

    // Wrapper class for clean JSON serialization
    global class ReferralResponse {
        public String referral_ref;
        public String patient_ref;
        public String specialty_code;
        public String specialty_display;
        public String priority;
        public Datetime window_start;
        public Datetime window_end;
        public String preferred_practitioner_ref;
        public String scheduling_status;
        public Datetime banner_seen_at;
        public String appointment_ref;
        public Datetime appointment_start;
        public Datetime sf_updated_at; 
    }

    global class ErrorResponse {
        public String error;
        public String message;

        public ErrorResponse(String error, String message) {
            this.error = error;
            this.message = message;
        }
    }
    }