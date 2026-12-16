@RestResource(urlMapping='/*')
global with sharing class CareMateGateway {

    private static final Integer DEFAULT_LIMIT = 50;
    private static final Integer MAX_LIMIT = 200;
    private static final String DEFAULT_VISIT_TYPE = 'Assessment';

    private static final Set<String> ALLOWED_STATUSES = new Set<String>{
        'AWAITING_SCHEDULING',
        'PATIENT_NOTIFIED',
        'BOOKING_IN_PROGRESS',
        'BOOKED',
        'SNOOZED',
        'DECLINED',
        'NEEDS_STAFF',
        'REOPENED',
        'COMPLETED',
        'CANCELLED',
        'ON_HOLD'
    };

    private static final Set<String> ALLOWED_REASON_CODES = new Set<String>{
        'NO_SCHEDULE',
        'NO_SLOTS',
        'BOOKING_FAILED',
        'PATIENT_PREFERS_CALL',
        'PATIENT_DECLINED',
        'OUT_OF_SCOPE',
        'PATIENT_AWARE_UNBOOKED'
    };

    private static final Set<String> APPOINTMENT_STATUSES = new Set<String>{
        'BOOKED',
        'ARRIVED',
        'FULFILLED',
        'NOSHOW',
        'CANCELLED',
        'ENTERED_IN_ERROR'
    };

    // ================================================================
    // HTTP GET
    // ================================================================

    @HttpGet
    global static void handleGet() {
        RestRequest req = RestContext.request;
        RestResponse res = RestContext.response;
        res.addHeader('Content-Type', 'application/json');

        String requestUri = normalizeUri(req.requestURI);
        String lastSegment =
            requestUri.substring(requestUri.lastIndexOf('/') + 1);

        if (String.isBlank(lastSegment) ||
            lastSegment.equalsIgnoreCase('referrals')) {
            getReferralsList(req, res);
        } else {
            getReferralById(lastSegment, res);
        }
    }

    // ================================================================
    // HTTP POST ROUTER
    // ================================================================

    @HttpPost
    global static void handlePost() {
        RestRequest req = RestContext.request;
        RestResponse res = RestContext.response;
        res.addHeader('Content-Type', 'application/json');

        List<String> segments = getPathSegments(req.requestURI);

        try {
            if (segments.isEmpty()) {
                sendError(res, 400, 'INVALID_ROUTE', 'Invalid endpoint.');
                return;
            }

            String resource = segments[segments.size() - 1];

            // POST /referrals
            if (segments.size() >= 1 &&
                resource.equalsIgnoreCase('referrals')) {
                handleReferralIngestion(req, res);
                return;
            }

            // POST /referrals/{id}/status
            if (segments.size() >= 3 &&
                segments[segments.size() - 3].equalsIgnoreCase('referrals') &&
                resource.equalsIgnoreCase('status')) {
                handleReferralStatus(req, res);
                return;
            }

            // POST /referrals/{id}/booking
            if (segments.size() >= 3 &&
                segments[segments.size() - 3].equalsIgnoreCase('referrals') &&
                resource.equalsIgnoreCase('booking')) {
                handleBooking(req, res);
                return;
            }

            // POST /appointments/{id}/status
            if (segments.size() >= 3 &&
                segments[segments.size() - 3].equalsIgnoreCase('appointments') &&
                resource.equalsIgnoreCase('status')) {
                handleAppointmentStatus(req, res);
                return;
            }

            sendError(
                res,
                400,
                'INVALID_ROUTE',
                'Unsupported POST endpoint.'
            );

        } catch (Exception ex) {
            sendError(res, 500, 'INTERNAL_ERROR', ex.getMessage());
        }
    }

    // ================================================================
    // POST /referrals
    // Upsert Person Account and ClinicalServiceRequest
    // ================================================================

    
private static void handleReferralIngestion(
        RestRequest req,
        RestResponse res
    ) {
        ReferralIngestRequest payload;

        try {
            payload = (ReferralIngestRequest) JSON.deserialize(
                req.requestBody.toString(),
                ReferralIngestRequest.class
            );
        } catch (Exception ex) {
            sendError(
                res,
                400,
                'VALIDATION_ERROR',
                'Invalid referral payload: ' + ex.getMessage()
            );
            return;
        }

        // Validate request
        if (payload == null ||
            payload.patient == null ||
            payload.referral == null) {

            sendError(
                res,
                400,
                'VALIDATION_ERROR',
                'patient and referral objects are required.'
            );
            return;
        }

        if (String.isBlank(payload.patient.patient_ref)) {
            sendError(
                res,
                400,
                'VALIDATION_ERROR',
                'patient.patient_ref is required.'
            );
            return;
        }

        if (String.isBlank(payload.patient.last_name)) {
            sendError(
                res,
                400,
                'VALIDATION_ERROR',
                'patient.last_name is required.'
            );
            return;
        }

        if (String.isBlank(payload.referral.referral_ref)) {
            sendError(
                res,
                400,
                'VALIDATION_ERROR',
                'referral.referral_ref is required.'
            );
            return;
        }

        Savepoint sp = Database.setSavepoint();

        try {
            // =====================================================
            // STEP 1: Get Person Account Record Type
            // =====================================================

            Schema.RecordTypeInfo personAccountRecordType =
                Schema.SObjectType.Account
                    .getRecordTypeInfosByDeveloperName()
                    .get('PersonAccount');

            if (personAccountRecordType == null) {
                Database.rollback(sp);

                sendError(
                    res,
                    500,
                    'CONFIGURATION_ERROR',
                    'PersonAccount record type was not found.'
                );
                return;
            }

            Id personAccountRecordTypeId =
                personAccountRecordType.getRecordTypeId();

            // =====================================================
            // STEP 2: Find existing Person Account
            // Uses RecordTypeId instead of IsPersonAccount
            // =====================================================

            List<Account> accounts = [
                SELECT Id,
                    RecordTypeId,
                    FirstName,
                    LastName,
                    FHIR_Patient_Id__c
                FROM Account
                WHERE FHIR_Patient_Id__c =
                    :payload.patient.patient_ref
                LIMIT 1
                FOR UPDATE
            ];

            Account patient;

            if (!accounts.isEmpty()) {

                patient = accounts[0];

                // Confirm that the matching Account is a Person Account
                if (patient.RecordTypeId != personAccountRecordTypeId) {
                    Database.rollback(sp);

                    sendError(
                        res,
                        409,
                        'INVALID_PATIENT',
                        'The matching Account is not a Person Account.'
                    );
                    return;
                }

            } else {

                // Create a new Person Account
                patient = new Account();
                patient.RecordTypeId = personAccountRecordTypeId;
            }

            // =====================================================
            // STEP 3: Populate Patient Details
            // =====================================================

            patient.FirstName = payload.patient.first_name;
            patient.LastName = payload.patient.last_name;
            patient.FHIR_Patient_Id__c =
                payload.patient.patient_ref;

            // Optional Person Account fields
            /*if (String.isNotBlank(payload.patient.email)) {
                patient.put('PersonEmail', payload.patient.email);
            }

            if (String.isNotBlank(payload.patient.birth_date)) {
                patient.put(
                    'PersonBirthdate',
                    Date.valueOf(payload.patient.birth_date)
                );
            }*/
            patient.FirstName = payload.patient.first_name;
            patient.LastName = payload.patient.last_name;
            patient.FHIR_Patient_Id__c = payload.patient.patient_ref;

            // Insert or update patient
            if (patient.Id == null) {
                insert patient;
            } else {
                update patient;
            }

            // =====================================================
            // STEP 4: Find Existing Clinical Service Request
            // =====================================================

            List<ClinicalServiceRequest> referrals = [
                SELECT Id,
                    FHIR_ServiceRequest_Id__c,
                    PatientId,
                    Status,
                    Type,
                    Specialty_Code__c,
                    Specialty_Display__c,
                    Priority,
                    Window_Start__c,
                    Window_End__c,
                    Preferred_Practitioner_Ref__c,
                    Scheduling_Status__c
                FROM ClinicalServiceRequest
                WHERE FHIR_ServiceRequest_Id__c =
                    :payload.referral.referral_ref
                LIMIT 1
                FOR UPDATE
            ];

            ClinicalServiceRequest csr;

            if (!referrals.isEmpty()) {

                csr = referrals[0];

            } else {

                csr = new ClinicalServiceRequest();
                csr.FHIR_ServiceRequest_Id__c =
                    payload.referral.referral_ref;
            }

            // =====================================================
            // STEP 5: Populate Referral Details
            // =====================================================

            csr.PatientId = patient.Id;

            csr.Status =
                String.isNotBlank(payload.referral.status)
                ? payload.referral.status
                : 'Active';

            csr.Type =
                String.isNotBlank(payload.referral.intent)
                ? payload.referral.intent
                : 'Order';

            csr.Specialty_Code__c =
                payload.referral.specialty_code;

            csr.Specialty_Display__c =
                payload.referral.specialty_display;

            csr.Priority = payload.referral.priority;

            csr.Preferred_Practitioner_Ref__c =
                payload.referral.preferred_practitioner_ref;

            if (String.isNotBlank(payload.referral.window_start)) {
                csr.Window_Start__c = Date.valueOf(
                    payload.referral.window_start.substring(0, 10)
                );
            }

            if (String.isNotBlank(payload.referral.window_end)) {
                csr.Window_End__c = Date.valueOf(
                    payload.referral.window_end.substring(0, 10)
                );
            }

            // =====================================================
            // STEP 6: Set Scheduling Status
            // =====================================================

            if (String.isNotBlank(payload.referral.scheduling_status)) {

                String schedulingStatus =
                    payload.referral.scheduling_status
                        .trim()
                        .toUpperCase();

                if (!ALLOWED_STATUSES.contains(schedulingStatus)) {
                    Database.rollback(sp);

                    sendError(
                        res,
                        400,
                        'VALIDATION_ERROR',
                        'Invalid scheduling_status.'
                    );
                    return;
                }

                csr.Scheduling_Status__c = schedulingStatus;

            } else if (csr.Id == null) {

                csr.Scheduling_Status__c = 'AWAITING_SCHEDULING';
            }

            // =====================================================
            // STEP 7: Insert or Update Referral
            // =====================================================

            if (csr.Id == null) {
                insert csr;
            } else {
                update csr;
            }

            // =====================================================
            // STEP 8: Return Success Response
            // =====================================================

            res.statusCode = 200;

            res.responseBody = Blob.valueOf(
                JSON.serialize(
                    new ReferralIngestResponse(
                        patient.Id,
                        csr.Id,
                        patient.FHIR_Patient_Id__c,
                        csr.FHIR_ServiceRequest_Id__c,
                        csr.Scheduling_Status__c
                    )
                )
            );

        } catch (DmlException ex) {

            Database.rollback(sp);

            sendError(
                res,
                400,
                'VALIDATION_ERROR',
                ex.getDmlMessage(0)
            );

        } catch (Exception ex) {

            Database.rollback(sp);

            sendError(
                res,
                500,
                'INTERNAL_ERROR',
                ex.getMessage()
            );
        }
    }


    // ================================================================
    // POST /referrals/{id}/status
    // Existing referral scheduling status functionality
    // ================================================================

    private static void handleReferralStatus(
        RestRequest req,
        RestResponse res
    ) {
        String serviceRequestId = getRouteId(req.requestURI);

        StatusTransitionRequest payload;

        try {
            payload = (StatusTransitionRequest) JSON.deserialize(
                req.requestBody.toString(),
                StatusTransitionRequest.class
            );
        } catch (Exception ex) {
            sendError(res, 400, 'VALIDATION_ERROR',
                'Malformed JSON payload: ' + ex.getMessage());
            return;
        }

        if (payload == null ||
            String.isBlank(payload.event_id) ||
            String.isBlank(payload.status) ||
            String.isBlank(payload.occurred_at)) {
            sendError(res, 400, 'VALIDATION_ERROR',
                'event_id, status and occurred_at are required.');
            return;
        }

        Datetime occurredAt;
        Datetime snoozeUntil;

        try {
            occurredAt = parseIsoDatetime(payload.occurred_at);

            if (String.isNotBlank(payload.snooze_until)) {
                snoozeUntil =
                    parseIsoDatetime(payload.snooze_until);
            }
        } catch (Exception ex) {
            sendError(res, 400, 'VALIDATION_ERROR', ex.getMessage());
            return;
        }

        String normalizedStatus =
            payload.status.trim().toUpperCase();

        if (!ALLOWED_STATUSES.contains(normalizedStatus)) {
            sendError(res, 409, 'INVALID_TRANSITION',
                'Unsupported status: ' + payload.status);
            return;
        }

        String normalizedReason =
            String.isNotBlank(payload.reason_code)
            ? payload.reason_code.trim().toUpperCase()
            : null;

        if (normalizedStatus == 'NEEDS_STAFF' &&
            String.isBlank(normalizedReason)) {
            sendError(res, 400, 'VALIDATION_ERROR',
                'reason_code is required for NEEDS_STAFF.');
            return;
        }

        if (String.isNotBlank(normalizedReason) &&
            !ALLOWED_REASON_CODES.contains(normalizedReason)) {
            sendError(res, 400, 'VALIDATION_ERROR',
                'Invalid reason_code: ' + normalizedReason);
            return;
        }

        if (normalizedStatus == 'SNOOZED' &&
            snoozeUntil == null) {
            sendError(res, 400, 'VALIDATION_ERROR',
                'snooze_until is required for SNOOZED.');
            return;
        }

        Savepoint sp = Database.setSavepoint();

        try {
            List<ClinicalServiceRequest> records = [
                SELECT Id, FHIR_ServiceRequest_Id__c,
                       PatientId, Scheduling_Status__c,
                       Snooze_Until__c, LastModifiedDate
                FROM ClinicalServiceRequest
                WHERE FHIR_ServiceRequest_Id__c = :serviceRequestId
                LIMIT 1
                FOR UPDATE
            ];

            if (records.isEmpty()) {
                sendError(res, 404, 'REFERRAL_NOT_FOUND',
                    'No referral found: ' + serviceRequestId);
                return;
            }

            ClinicalServiceRequest csr = records[0];

            csr.Scheduling_Status__c = normalizedStatus;
            csr.Snooze_Until__c =
                normalizedStatus == 'SNOOZED' ? snoozeUntil : null;

            update csr;

            Id createdCaseId;

            if (normalizedStatus == 'NEEDS_STAFF') {
                Case staffCase = buildNeedsStaffCase(
                    csr,
                    normalizedReason,
                    payload.event_id,
                    occurredAt
                );

                insert staffCase;
                createdCaseId = staffCase.Id;
            }

            csr = [
                SELECT Id, FHIR_ServiceRequest_Id__c,
                       Scheduling_Status__c, Snooze_Until__c,
                       LastModifiedDate
                FROM ClinicalServiceRequest
                WHERE Id = :csr.Id
                LIMIT 1
            ];

            res.statusCode = 200;
            res.responseBody = Blob.valueOf(JSON.serialize(
                buildStatusResponse(
                    csr,
                    payload.event_id,
                    normalizedReason,
                    createdCaseId,
                    false
                )
            ));

        } catch (DmlException ex) {
            Database.rollback(sp);
            sendError(res, 400, 'VALIDATION_ERROR',
                ex.getDmlMessage(0));
        } catch (Exception ex) {
            Database.rollback(sp);
            sendError(res, 500, 'INTERNAL_ERROR', ex.getMessage());
        }
    }

    // ================================================================
    // POST /referrals/{id}/booking
    // Create/update ServiceAppointment and CareServiceVisit
    // ================================================================

    /*private static void handleBooking(
        RestRequest req,
        RestResponse res
    ) {
        String referralRef = getRouteId(req.requestURI);

        BookingRequest payload;

        try {
            payload = (BookingRequest) JSON.deserialize(
                req.requestBody.toString(),
                BookingRequest.class
            );
        } catch (Exception ex) {
            sendError(res, 400, 'VALIDATION_ERROR',
                'Invalid booking payload: ' + ex.getMessage());
            return;
        }

        if (payload == null ||
            String.isBlank(payload.appointment_ref) ||
            String.isBlank(payload.appointment_start) ||
            String.isBlank(payload.appointment_end)) {
            sendError(res, 400, 'VALIDATION_ERROR',
                'appointment_ref, appointment_start and appointment_end are required.');
            return;
        }

        Datetime startTime;
        Datetime endTime;

        try {
            startTime = parseIsoDatetime(payload.appointment_start);
            endTime = parseIsoDatetime(payload.appointment_end);
        } catch (Exception ex) {
            sendError(res, 400, 'VALIDATION_ERROR', ex.getMessage());
            return;
        }

        if (endTime <= startTime) {
            sendError(res, 400, 'VALIDATION_ERROR',
                'appointment_end must be after appointment_start.');
            return;
        }

        Savepoint sp = Database.setSavepoint();

        try {
            List<ClinicalServiceRequest> referrals = [
                SELECT Id, FHIR_ServiceRequest_Id__c,
                       PatientId, Scheduling_Status__c
                FROM ClinicalServiceRequest
                WHERE FHIR_ServiceRequest_Id__c = :referralRef
                LIMIT 1
                FOR UPDATE
            ];

            if (referrals.isEmpty()) {
                sendError(res, 404, 'REFERRAL_NOT_FOUND',
                    'Referral not found: ' + referralRef);
                return;
            }

            ClinicalServiceRequest csr = referrals[0];

            List<ServiceAppointment> appointments = [
                SELECT Id, FHIR_Appointment_Id__c,
                       Referral__c, FHIR_Status__c,
                       FHIR_Version__c, Practitioner_Display__c,
                       Location_Display__c, SchedStartTime,
                       SchedEndTime, Status
                FROM ServiceAppointment
                WHERE FHIR_Appointment_Id__c =
                    :payload.appointment_ref
                LIMIT 1
                FOR UPDATE
            ];

            ServiceAppointment appointment;

            if (appointments.isEmpty()) {
                appointment = new ServiceAppointment();
                appointment.FHIR_Appointment_Id__c =
                    payload.appointment_ref;

                // The org validation rule prevents new records
                // from being inserted as Scheduled or Dispatched.
                appointment.Status = 'None';
            } else {
                appointment = appointments[0];
            }

            // Standard Salesforce parent relationship
            //appointment.ParentRecordId = csr.Id;

            // Custom referral relationship
            appointment.Referral__c = csr.Id;

            appointment.FHIR_Status__c = 'BOOKED';
            appointment.SchedStartTime = startTime;
            appointment.SchedEndTime = endTime;
            appointment.Practitioner_Display__c =
                payload.practitioner_ref;
            appointment.Location_Display__c = payload.location;

            if (String.isNotBlank(payload.fhir_version)) {
                validateNumericVersion(payload.fhir_version);
                appointment.FHIR_Version__c = payload.fhir_version;
            }

            if (appointment.Id == null) {
                insert appointment;
            } else {
                update appointment;
            }

            // Create or update the associated CareServiceVisit.
            upsertCareServiceVisit(
                csr,
                appointment.Id,
                payload.visit_type
            );

            csr.Appointment_Ref__c =
                payload.appointment_ref;
            csr.Appointment_Start__c = startTime;
            csr.Scheduling_Status__c = 'BOOKED';
            update csr;

            res.statusCode = 200;
            res.responseBody = Blob.valueOf(JSON.serialize(
                new BookingResponse(
                    csr.FHIR_ServiceRequest_Id__c,
                    appointment.FHIR_Appointment_Id__c,
                    appointment.Id,
                    'BOOKED',
                    startTime,
                    endTime
                )
            ));

        } catch (DmlException ex) {
            Database.rollback(sp);
            sendError(res, 400, 'VALIDATION_ERROR',
                ex.getDmlMessage(0));
        } catch (Exception ex) {
            Database.rollback(sp);
            sendError(res, 500, 'INTERNAL_ERROR', ex.getMessage());
        }
    }*/

    private static void handleBooking(
        RestRequest req,
        RestResponse res
    ) {
        String referralRef = getRouteId(req.requestURI);
    
        BookingRequest payload;
    
        try {
            // Replace reserved Apex keyword "end" before deserializing
            String sanitizedJson = req.requestBody.toString()
                .replaceAll('"end"\\s*:', '"end_x":');
    
            payload = (BookingRequest) JSON.deserialize(
                sanitizedJson,
                BookingRequest.class
            );
        } catch (Exception ex) {
            sendError(res, 400, 'VALIDATION_ERROR',
                'Invalid booking payload: ' + ex.getMessage());
            return;
        }
    
        String rawStart = String.isNotBlank(payload?.start)
            ? payload.start
            : payload?.appointment_start;
    
        String rawEnd = String.isNotBlank(payload?.end_x)
            ? payload.end_x
            : payload?.appointment_end;
    
        if (payload == null ||
            String.isBlank(payload.appointment_ref) ||
            String.isBlank(rawStart) ||
            String.isBlank(rawEnd)) {
            sendError(res, 400, 'VALIDATION_ERROR',
                'appointment_ref, start (or appointment_start) and end (or appointment_end) are required.');
            return;
        }
    
        Datetime startTime;
        Datetime endTime;
    
        try {
            startTime = parseIsoDatetime(rawStart);
            endTime = parseIsoDatetime(rawEnd);
        } catch (Exception ex) {
            sendError(res, 400, 'VALIDATION_ERROR', ex.getMessage());
            return;
        }
    
        if (endTime <= startTime) {
            sendError(res, 400, 'VALIDATION_ERROR',
                'end must be after start.');
            return;
        }
    
        Savepoint sp = Database.setSavepoint();
    
        try {
            List<ClinicalServiceRequest> referrals = [
                SELECT Id, FHIR_ServiceRequest_Id__c,
                       PatientId, Patient.PersonContactId,
                       Scheduling_Status__c
                FROM ClinicalServiceRequest
                WHERE FHIR_ServiceRequest_Id__c = :referralRef
                LIMIT 1
                FOR UPDATE
            ];
    
            if (referrals.isEmpty()) {
                sendError(res, 404, 'REFERRAL_NOT_FOUND',
                    'Referral not found: ' + referralRef);
                return;
            }
    
            ClinicalServiceRequest csr = referrals[0];
    
            List<ServiceAppointment> appointments = [
                SELECT Id, FHIR_Appointment_Id__c,
                       Referral__c, FHIR_Status__c,
                       FHIR_Version__c, Practitioner_Display__c,
                       Location_Display__c, SchedStartTime,
                       SchedEndTime, Status, ParentRecordId, ContactId
                FROM ServiceAppointment
                WHERE FHIR_Appointment_Id__c = :payload.appointment_ref
                LIMIT 1
                FOR UPDATE
            ];
    
            ServiceAppointment appointment;
    
            if (appointments.isEmpty()) {
                appointment = new ServiceAppointment();
                appointment.FHIR_Appointment_Id__c = payload.appointment_ref;
                appointment.ParentRecordId = csr.PatientId;
                appointment.Status = 'None';
            } else {
                appointment = appointments[0];
            }
    
            if (csr.Patient != null && csr.Patient.PersonContactId != null) {
                appointment.ContactId = csr.Patient.PersonContactId;
            }
    
            appointment.Referral__c = csr.Id;
            appointment.FHIR_Status__c = 'BOOKED';
            appointment.EarliestStartTime = startTime;
            appointment.DueDate = endTime;
            appointment.SchedStartTime = startTime;
            appointment.SchedEndTime = endTime;
            appointment.ArrivalWindowStartTime = startTime;
            appointment.ArrivalWindowEndTime = endTime;
    
            String practitionerName = String.isNotBlank(payload.practitioner_display)
                ? payload.practitioner_display
                : payload.practitioner_ref;
            appointment.Practitioner_Display__c = practitionerName;
            appointment.Subject = practitionerName;
    
            String locationValue = String.isNotBlank(payload.location_display)
                ? payload.location_display
                : (String.isNotBlank(payload.location) ? payload.location : payload.location_ref);
            appointment.Location_Display__c = locationValue;
    
            if (String.isNotBlank(payload.fhir_version)) {
                validateNumericVersion(payload.fhir_version);
                appointment.FHIR_Version__c = payload.fhir_version;
            }
    
            if (appointment.Id == null) {
                insert appointment;
            } else {
                update appointment;
            }
    
            upsertCareServiceVisit(
                csr,
                appointment.Id,
                payload.visit_type
            );
    
            csr.Service_Appointment__c = appointment.Id;
            csr.Appointment_Ref__c = payload.appointment_ref;
            csr.Appointment_Start__c = startTime;
            csr.Scheduling_Status__c = 'BOOKED';
            update csr;
    
            // Close any open coordinator Case linked to this referral
            List<Case> openCases = [
                SELECT Id, Status, Service_Appointment__c
                FROM Case
                WHERE IsClosed = false
                  AND (Clinical_Service_Request__c = :csr.Id
                       OR Referral_Follow_up__c = :csr.Id
                       OR Referral__c = :csr.Id)
            ];
            for (Case c : openCases) {
                c.Service_Appointment__c = appointment.Id;
                c.Status = 'Closed';
            }
            if (!openCases.isEmpty()) {
                update openCases;
            }
    
            res.statusCode = 200;
            res.responseBody = Blob.valueOf(JSON.serialize(
                new BookingResponse(
                    csr.FHIR_ServiceRequest_Id__c,
                    appointment.FHIR_Appointment_Id__c,
                    appointment.Id,
                    'BOOKED',
                    startTime,
                    endTime
                )
            ));
    
        } catch (DmlException ex) {
            Database.rollback(sp);
            sendError(res, 400, 'VALIDATION_ERROR',
                ex.getDmlMessage(0));
        } catch (Exception ex) {
            Database.rollback(sp);
            sendError(res, 500, 'INTERNAL_ERROR', ex.getMessage());
        }
    }

    // ================================================================
    // POST /appointments/{id}/status
    // Process EHR appointment status and version
    // ================================================================

    private static void handleAppointmentStatus(
        RestRequest req,
        RestResponse res
    ) {
        String appointmentRef = getRouteId(req.requestURI);

        AppointmentStatusRequest payload;

        try {
            payload = (AppointmentStatusRequest) JSON.deserialize(
                req.requestBody.toString(),
                AppointmentStatusRequest.class
            );
        } catch (Exception ex) {
            sendError(res, 400, 'VALIDATION_ERROR',
                'Invalid appointment status payload: ' + ex.getMessage());
            return;
        }

        if (payload == null ||
            String.isBlank(payload.status) ||
            String.isBlank(payload.fhir_version)) {
            sendError(res, 400, 'VALIDATION_ERROR',
                'status and fhir_version are required.');
            return;
        }

        String incomingStatus = payload.status.trim().toUpperCase();

        if (!APPOINTMENT_STATUSES.contains(incomingStatus)) {
            sendError(res, 400, 'INVALID_APPOINTMENT_STATUS',
                'Unsupported appointment status: ' + incomingStatus);
            return;
        }

        Decimal incomingVersion;

        try {
            incomingVersion = validateNumericVersion(
                payload.fhir_version
            );
        } catch (Exception ex) {
            sendError(res, 400, 'INVALID_VERSION', ex.getMessage());
            return;
        }

        Savepoint sp = Database.setSavepoint();

        try {
            List<ServiceAppointment> appointments = [
                SELECT Id, FHIR_Appointment_Id__c,
                       Referral__c, FHIR_Status__c,
                       FHIR_Version__c, Practitioner_Display__c,
                       Location_Display__c
                FROM ServiceAppointment
                WHERE FHIR_Appointment_Id__c = :appointmentRef
                LIMIT 1
                FOR UPDATE
            ];

            if (appointments.isEmpty()) {
                sendError(res, 404, 'APPOINTMENT_NOT_FOUND',
                    'Appointment not found: ' + appointmentRef);
                return;
            }

            ServiceAppointment appointment = appointments[0];

            // Ignore duplicate or older versions.
            if (String.isNotBlank(appointment.FHIR_Version__c)) {
                Decimal storedVersion;

                try {
                    storedVersion = validateNumericVersion(
                        appointment.FHIR_Version__c
                    );
                } catch (Exception ex) {
                    sendError(res, 409, 'INVALID_STORED_VERSION',
                        'Stored FHIR_Version__c is not numeric.');
                    return;
                }

                if (incomingVersion <= storedVersion) {
                    res.statusCode = 200;
                    res.responseBody = Blob.valueOf(JSON.serialize(
                        new AppointmentStatusResponse(
                            appointmentRef,
                            appointment.FHIR_Status__c,
                            appointment.FHIR_Version__c,
                            'IGNORED_OLDER_OR_DUPLICATE_VERSION',
                            true
                        )
                    ));
                    return;
                }
            }

            if (appointment.Referral__c == null) {
                sendError(res, 409, 'REFERRAL_NOT_LINKED',
                    'Appointment does not have a linked referral.');
                return;
            }

            ClinicalServiceRequest csr = [
                SELECT Id, FHIR_ServiceRequest_Id__c,
                       PatientId, Scheduling_Status__c
                FROM ClinicalServiceRequest
                WHERE Id = :appointment.Referral__c
                LIMIT 1
                FOR UPDATE
            ];

            // Update the appointment's EHR fields.
            appointment.FHIR_Status__c = incomingStatus;
            appointment.FHIR_Version__c = payload.fhir_version;
            /*appointment.Practitioner_Display__c = payload.practitioner_ref;
            appointment.Location_Display__c = payload.location;*/

            update appointment;

            // Update or create the CareServiceVisit.
            upsertCareServiceVisit(
                csr,
                appointment.Id,
                null
            );

            // G6 referral status mapping.
            // ARRIVED must not change the referral status.
            if (incomingStatus == 'FULFILLED') {
                csr.Scheduling_Status__c = 'COMPLETED';
                update csr;
            } else if (
                incomingStatus == 'NOSHOW' ||
                incomingStatus == 'CANCELLED' ||
                incomingStatus == 'ENTERED_IN_ERROR'
            ) {
                csr.Scheduling_Status__c = 'REOPENED';
                update csr;
            }
            // BOOKED and ARRIVED do not change the referral here.

            res.statusCode = 200;
            res.responseBody = Blob.valueOf(JSON.serialize(
                new AppointmentStatusResponse(
                    appointmentRef,
                    incomingStatus,
                    payload.fhir_version,
                    'PROCESSED',
                    false
                )
            ));

        } catch (DmlException ex) {
            Database.rollback(sp);
            sendError(res, 400, 'VALIDATION_ERROR',
                ex.getDmlMessage(0));
        } catch (Exception ex) {
            Database.rollback(sp);
            sendError(res, 500, 'INTERNAL_ERROR', ex.getMessage());
        }
    }

    // ================================================================
    // CareServiceVisit helper
    // Uses dynamic fields to avoid hard-coding optional org fields.
    // ================================================================

/*    
private static void upsertCareServiceVisit(
        ClinicalServiceRequest csr,
        Id appointmentId,
        String fhirStatus,
        String practitioner,
        String location,
        String requestedVisitType
    ) {
        List<CareServiceVisit> existingVisits = [
            SELECT Id, VisitId
            FROM CareServiceVisit
            WHERE VisitId = :appointmentId
            LIMIT 1
        ];

        CareServiceVisit visit;

        if (existingVisits.isEmpty()) {
            visit = new CareServiceVisit();
        } else {
            visit = existingVisits[0];
        }

        visit.AccountId = csr.PatientId;
        visit.ServiceRequestId = csr.Id;
        visit.VisitId = appointmentId;
        visit.Referral__c = csr.Id;
        visit.FHIR_Status__c = fhirStatus;
        visit.Practitioner_Display__c = practitioner;
        visit.Location_Display__c = location;

        visit.VisitType = String.isNotBlank(requestedVisitType)
            ? requestedVisitType
            : DEFAULT_VISIT_TYPE;

        if (visit.Id == null) {
            insert visit;
        } else {
            update visit;
        }
    }*/

/*
private static void upsertCareServiceVisit(
        ClinicalServiceRequest csr,
        Id appointmentId,
        String requestedVisitType
    ) {
        List<CareServiceVisit> existingVisits = [
            SELECT Id, VisitId
            FROM CareServiceVisit
            WHERE VisitId = :appointmentId
            LIMIT 1
        ];

        CareServiceVisit visit;

        if (existingVisits.isEmpty()) {
            visit = new CareServiceVisit();
        } else {
            visit = existingVisits[0];
        }

        // Patient relationship
        visit.AccountId = csr.PatientId;

        // Referral relationship
        visit.ServiceRequestId = csr.Id;

        // Link visit to ServiceAppointment
        visit.VisitId = appointmentId;

        // Default visit type
        visit.VisitType = String.isNotBlank(requestedVisitType)
            ? requestedVisitType
            : 'Assessment';

        if (visit.Id == null) {
            insert visit;
        } else {
            update visit;
        }
    }*/
    private static void upsertCareServiceVisit(
        ClinicalServiceRequest csr,
        Id appointmentId,
        String requestedVisitType
    ) {
        List<CareServiceVisit> existingVisits = [
            SELECT Id, VisitId
            FROM CareServiceVisit
            WHERE VisitId = :appointmentId
            LIMIT 1
        ];

        CareServiceVisit visit;

        if (existingVisits.isEmpty()) {
            visit = new CareServiceVisit();
        } else {
            visit = existingVisits[0];
        }

        visit.AccountId = csr.PatientId;
        visit.ServiceRequestId = csr.Id;
        visit.VisitId = appointmentId;

        visit.VisitType = String.isNotBlank(requestedVisitType)
            ? requestedVisitType
            : 'Assessment';

        if (visit.Id == null) {
            insert visit;
        } else {
            update visit;
        }
    }

    private static void setFieldIfAvailable(
        SObject record,
        String fieldName,
        Object fieldValue
    ) {
        if (fieldValue == null || record == null) {
            return;
        }

        Map<String, Schema.SObjectField> fields =
            record.getSObjectType().getDescribe().fields.getMap();

        if (fields.containsKey(fieldName)) {
            record.put(fieldName, fieldValue);
        }
    }

    // ================================================================
    // EXISTING GET IMPLEMENTATION
    // ================================================================

    private static void getReferralById(
        String serviceRequestId,
        RestResponse res
    ) {
        try {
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
                sendError(res, 404, 'REFERRAL_NOT_FOUND',
                    'No such referral or request');
                return;
            }

            ReferralResponse payload =
                mapToReferralResponse(csrRecords[0]);

            res.statusCode = 200;
            res.responseBody =
                Blob.valueOf(JSON.serializePretty(payload));

        } catch (Exception ex) {
            sendError(res, 500, 'INTERNAL_ERROR', ex.getMessage());
        }
    }

    private static void getReferralsList(
        RestRequest req,
        RestResponse res
    ) {
        try {
            Map<String, String> params = req.params;
            Datetime asOf = Datetime.now();

            if (!params.containsKey('updated_since') ||
                String.isBlank(params.get('updated_since'))) {
                sendError(res, 400, 'VALIDATION_ERROR',
                    'Body failed validation');
                return;
            }

            Datetime updatedSince =
                parseIsoDatetime(params.get('updated_since'));

            Integer pageLimit = DEFAULT_LIMIT;

            if (params.containsKey('limit') &&
                String.isNotBlank(params.get('limit'))) {
                pageLimit = Integer.valueOf(params.get('limit'));

                if (pageLimit <= 0 || pageLimit > MAX_LIMIT) {
                    sendError(res, 400, 'VALIDATION_ERROR',
                        'Body failed validation');
                    return;
                }
            }

            List<String> statuses = new List<String>();

            if (params.containsKey('status') &&
                String.isNotBlank(params.get('status'))) {
                for (String statusValue :
                    params.get('status').split(',')) {
                    if (String.isNotBlank(statusValue)) {
                        statuses.add(statusValue.trim());
                    }
                }
            }

            Datetime cursorTs;
            Id cursorId;

            if (params.containsKey('cursor') &&
                String.isNotBlank(params.get('cursor'))) {
                CursorPayload decoded =
                    decodeCursor(params.get('cursor'));
                cursorTs = decoded.ts;
                cursorId = decoded.id;
            }

            List<String> whereClauses = new List<String>();
            whereClauses.add('LastModifiedDate <= :asOf');
            whereClauses.add('LastModifiedDate >= :updatedSince');

            if (!statuses.isEmpty()) {
                whereClauses.add('Scheduling_Status__c IN :statuses');
            }

            if (cursorTs != null && cursorId != null) {
                whereClauses.add(
                    '(LastModifiedDate > :cursorTs OR ' +
                    '(LastModifiedDate = :cursorTs AND Id > :cursorId))'
                );
            }

            Integer queryLimit = pageLimit + 1;

            String soql =
                'SELECT Id, FHIR_ServiceRequest_Id__c, ' +
                'Patient.FHIR_Patient_Id__c, ' +
                'Specialty_Code__c, Specialty_Display__c, ' +
                'Priority, Window_Start__c, Window_End__c, ' +
                'Preferred_Practitioner_Ref__c, ' +
                'Scheduling_Status__c, Banner_Seen_At__c, ' +
                'Appointment_Ref__c, Appointment_Start__c, ' +
                'LastModifiedDate ' +
                'FROM ClinicalServiceRequest ' +
                'WHERE ' + String.join(whereClauses, ' AND ') + ' ' +
                'ORDER BY LastModifiedDate ASC, Id ASC ' +
                'LIMIT :queryLimit';

            List<ClinicalServiceRequest> records =
                Database.query(soql);

            Boolean hasMore = records.size() > pageLimit;
            Integer returnCount =
                hasMore ? pageLimit : records.size();

            List<ReferralResponse> items =
                new List<ReferralResponse>();

            for (Integer i = 0; i < returnCount; i++) {
                items.add(mapToReferralResponse(records[i]));
            }

            String nextCursor;

            if (hasMore) {
                ClinicalServiceRequest lastItem =
                    records[returnCount - 1];

                nextCursor = encodeCursor(
                    lastItem.LastModifiedDate,
                    lastItem.Id
                );
            }

            ReferralListResponse listPayload =
                new ReferralListResponse();

            listPayload.items = items;
            listPayload.next_cursor = nextCursor;
            listPayload.as_of = asOf;

            res.statusCode = 200;
            res.responseBody =
                Blob.valueOf(JSON.serialize(listPayload));

        } catch (QueryException ex) {
            sendError(res, 400, 'VALIDATION_ERROR',
                'Body failed validation');
        } catch (IllegalArgumentException ex) {
            sendError(res, 400, 'VALIDATION_ERROR', ex.getMessage());
        } catch (Exception ex) {
            sendError(res, 500, 'INTERNAL_ERROR', ex.getMessage());
        }
    }

    // ================================================================
    // CASE HELPER
    // ================================================================

    private static Case buildNeedsStaffCase(
        ClinicalServiceRequest csr,
        String reasonCode,
        String eventId,
        Datetime occurredAt
    ) {
        Case newCase = new Case();
        newCase.Subject =
            'Referral Needs Staff - ' +
            csr.FHIR_ServiceRequest_Id__c +
            ' (' + reasonCode + ')';

        newCase.Status = 'New';
        newCase.Origin = 'API';
        newCase.Reason = reasonCode;
        newCase.AccountId = csr.PatientId;
        newCase.Reason_Code__c = reasonCode;
        newCase.Clinical_Service_Request__c = csr.Id;
        newCase.Description =
            'Referral requires staff intervention.\n' +
            'ServiceRequest ID: ' +
            csr.FHIR_ServiceRequest_Id__c + '\n' +
            'Reason Code: ' + reasonCode + '\n' +
            'Event ID: ' + eventId + '\n' +
            'Occurred At: ' +
            occurredAt.formatGmt('yyyy-MM-dd\'T\'HH:mm:ss\'Z\'');

        return newCase;
    }

    // ================================================================
    // GENERAL HELPERS
    // ================================================================

    private static String normalizeUri(String requestUri) {
        if (String.isBlank(requestUri)) {
            return '';
        }

        return requestUri.endsWith('/')
            ? requestUri.substring(0, requestUri.length() - 1)
            : requestUri;
    }

    private static List<String> getPathSegments(String requestUri) {
        List<String> result = new List<String>();

        for (String segment : normalizeUri(requestUri).split('/')) {
            if (String.isNotBlank(segment)) {
                result.add(segment);
            }
        }

        return result;
    }

    private static String getRouteId(String requestUri) {
        List<String> segments = getPathSegments(requestUri);

        if (segments.size() < 3) {
            return null;
        }

        return segments[segments.size() - 2];
    }

    private static ReferralResponse mapToReferralResponse(
        ClinicalServiceRequest csr
    ) {
        ReferralResponse payload = new ReferralResponse();

        payload.referral_ref = csr.FHIR_ServiceRequest_Id__c;
        payload.patient_ref =
            csr.Patient != null
            ? csr.Patient.FHIR_Patient_Id__c
            : null;

        payload.specialty_code = csr.Specialty_Code__c;
        payload.specialty_display = csr.Specialty_Display__c;
        payload.priority = csr.Priority;
        payload.window_start = csr.Window_Start__c;
        payload.window_end = csr.Window_End__c;
        payload.preferred_practitioner_ref =
            csr.Preferred_Practitioner_Ref__c;
        payload.scheduling_status = csr.Scheduling_Status__c;
        payload.banner_seen_at = csr.Banner_Seen_At__c;
        payload.appointment_ref = csr.Appointment_Ref__c;
        payload.appointment_start = csr.Appointment_Start__c;
        payload.sf_updated_at = csr.LastModifiedDate;

        return payload;
    }

    private static StatusTransitionResponse buildStatusResponse(
        ClinicalServiceRequest csr,
        String eventId,
        String reasonCode,
        Id caseId,
        Boolean duplicateEvent
    ) {
        StatusTransitionResponse response =
            new StatusTransitionResponse();

        response.referral_ref = csr.FHIR_ServiceRequest_Id__c;
        response.event_id = eventId;
        response.scheduling_status = csr.Scheduling_Status__c;
        response.reason_code = reasonCode;
        response.case_id = caseId;
        response.snooze_until = csr.Snooze_Until__c;
        response.sf_updated_at = csr.LastModifiedDate;
        response.idempotent_replay = duplicateEvent;

        return response;
    }

    private static Datetime parseIsoDatetime(String isoString) {
        try {
            return (Datetime) JSON.deserialize(
                '"' + isoString.trim() + '"',
                Datetime.class
            );
        } catch (Exception ex) {
            throw new IllegalArgumentException(
                'Invalid ISO-8601 timestamp: ' + isoString
            );
        }
    }

    private static Decimal validateNumericVersion(String versionValue) {
        if (String.isBlank(versionValue)) {
            throw new IllegalArgumentException(
                'FHIR version is required.'
            );
        }

        try {
            Decimal versionNumber = Decimal.valueOf(versionValue.trim());

            if (versionNumber < 0) {
                throw new IllegalArgumentException(
                    'FHIR version cannot be negative.'
                );
            }

            return versionNumber;
        } catch (Exception ex) {
            throw new IllegalArgumentException(
                'FHIR_Version__c must contain a numeric value.'
            );
        }
    }

    private static String encodeCursor(Datetime ts, Id recordId) {
        CursorPayload cursor = new CursorPayload();
        cursor.ts = ts;
        cursor.id = recordId;

        return EncodingUtil.base64Encode(
            Blob.valueOf(JSON.serialize(cursor))
        );
    }

    private static CursorPayload decodeCursor(String cursorToken) {
        try {
            String rawJson =
                EncodingUtil.base64Decode(cursorToken).toString();

            CursorPayload cursor =
                (CursorPayload) JSON.deserialize(
                    rawJson,
                    CursorPayload.class
                );

            if (cursor == null ||
                cursor.ts == null ||
                cursor.id == null) {
                throw new IllegalArgumentException(
                    'Malformed cursor payload.'
                );
            }

            return cursor;

        } catch (Exception ex) {
            throw new IllegalArgumentException(
                'Invalid pagination cursor.'
            );
        }
    }

    private static void sendError(
        RestResponse res,
        Integer statusCode,
        String errorCode,
        String message
    ) {
        res.statusCode = statusCode;
        res.responseBody = Blob.valueOf(
            JSON.serialize(new ErrorResponse(errorCode, message))
        );
    }

    // ================================================================
    // REQUEST DTOs
    // ================================================================

    global class ReferralIngestRequest {
        public PatientIngestRequest patient;
        public ReferralIngestDetail referral;
    }

    global class PatientIngestRequest {
        public String patient_ref;
        public String first_name;
        public String last_name;
        public String email;
        public String birth_date;
    }

    global class ReferralIngestDetail {
        public String referral_ref;
        public String status;
        public String intent;
        public String specialty_code;
        public String specialty_display;
        public String priority;
        public String window_start;
        public String window_end;
        public String preferred_practitioner_ref;
        public String scheduling_status;
    }

    global class StatusTransitionRequest {
        public String event_id;
        public String status;
        public String reason_code;
        public String snooze_until;
        public String occurred_at;
    }

    /*global class BookingRequest {
        public String appointment_ref;
        public String appointment_start;
        public String appointment_end;
        public String practitioner_ref;
        public String location;
        public String fhir_version;
        public String visit_type;
    }*/
    global class BookingRequest {
        public String appointment_ref;
        public String start;
        public String end_x; // Populated by replacing "end" before JSON.deserialize
        public String appointment_start;
        public String appointment_end;
        public String practitioner_ref;
        public String practitioner_display;
        public String location_ref;
        public String location_display;
        public String location;
        public String booked_via;
        public String fhir_version;
        public String visit_type;
    }

    global class AppointmentStatusRequest {
        public String status;
        public String fhir_version;
        public String event_id;
        public String occurred_at;
    }

    // ================================================================
    // RESPONSE DTOs
    // ================================================================

    global class ReferralIngestResponse {
        public Id patient_sf_id;
        public Id referral_sf_id;
        public String patient_ref;
        public String referral_ref;
        public String scheduling_status;

        public ReferralIngestResponse(
            Id patientId,
            Id referralId,
            String patientRef,
            String referralRef,
            String schedulingStatus
        ) {
            patient_sf_id = patientId;
            referral_sf_id = referralId;
            patient_ref = patientRef;
            referral_ref = referralRef;
            scheduling_status = schedulingStatus;
        }
    }

    global class BookingResponse {
        public String referral_ref;
        public String appointment_ref;
        public Id appointment_sf_id;
        public String appointment_status;
        public Datetime appointment_start;
        public Datetime appointment_end;

        public BookingResponse(
            String referralRef,
            String appointmentRef,
            Id appointmentId,
            String statusValue,
            Datetime startValue,
            Datetime endValue
        ) {
            referral_ref = referralRef;
            appointment_ref = appointmentRef;
            appointment_sf_id = appointmentId;
            appointment_status = statusValue;
            appointment_start = startValue;
            appointment_end = endValue;
        }
    }

    global class AppointmentStatusResponse {
        public String appointment_ref;
        public String appointment_status;
        public String fhir_version;
        public String processing_result;
        public Boolean ignored;

        public AppointmentStatusResponse(
            String appointmentRef,
            String statusValue,
            String versionValue,
            String result,
            Boolean wasIgnored
        ) {
            appointment_ref = appointmentRef;
            appointment_status = statusValue;
            fhir_version = versionValue;
            processing_result = result;
            ignored = wasIgnored;
        }
    }

    global class ReferralListResponse {
        public List<ReferralResponse> items;
        public String next_cursor;
        public Datetime as_of;
    }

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

    global class StatusTransitionResponse {
        public String referral_ref;
        public String event_id;
        public String scheduling_status;
        public String reason_code;
        public Datetime snooze_until;
        public Datetime sf_updated_at;
        public Boolean idempotent_replay;
        public Id case_id;
    }

    global class ErrorResponse {
        public String error;
        public String message;

        public ErrorResponse(String errorValue, String messageValue) {
            error = errorValue;
            message = messageValue;
        }
    }

    private class CursorPayload {
        public Datetime ts;
        public Id id;
    }
}