@IsTest
private class CareMateGatewayTest {

    // =========================================================================
    // TEST DATA SETUP
    // =========================================================================

    @TestSetup
    static void setupTestData() {
        Id personAccountRtId = Schema.SObjectType.Account
            .getRecordTypeInfosByDeveloperName()
            .get('PersonAccount')
            .getRecordTypeId();

        Account patient = new Account(
            RecordTypeId = personAccountRtId,
            FirstName = 'Aarav',
            LastName = 'Sharma',
            FHIR_Patient_Id__c = 'PAT-1001'
        );
        insert patient;

        // Business Account to test 409 Non-Person Account conflict
        Id businessRtId = null;
        for (Schema.RecordTypeInfo rti : Schema.SObjectType.Account.getRecordTypeInfos()) {
            if (!rti.isMaster() && rti.getRecordTypeId() != personAccountRtId && rti.isAvailable()) {
                businessRtId = rti.getRecordTypeId();
                break;
            }
        }
        if (businessRtId != null) {
            insert new Account(
                RecordTypeId = businessRtId,
                Name = 'Non Person Clinic',
                FHIR_Patient_Id__c = 'PAT-BIZ-999'
            );
        }

        List<ClinicalServiceRequest> referrals = new List<ClinicalServiceRequest>{
            new ClinicalServiceRequest(
                FHIR_ServiceRequest_Id__c = 'REF-1001',
                PatientId = patient.Id,
                Status = 'Active',
                Type = 'Order',
                Specialty_Code__c = 'CARD',
                Specialty_Display__c = 'Cardiology',
                Priority = 'Routine',
                Scheduling_Status__c = 'AWAITING_SCHEDULING'
            ),
            new ClinicalServiceRequest(
                FHIR_ServiceRequest_Id__c = 'REF-1002',
                PatientId = patient.Id,
                Status = 'Active',
                Type = 'Order',
                Specialty_Code__c = 'DERM',
                Specialty_Display__c = 'Dermatology',
                Priority = 'Urgent',
                Scheduling_Status__c = 'PATIENT_NOTIFIED'
            )
        };
        insert referrals;

        // ParentRecordId is required by FSL.TR001_Service_BeforeInsert
        ServiceAppointment appt = new ServiceAppointment(
            ParentRecordId = patient.Id,
            FHIR_Appointment_Id__c = 'APPT-1001',
            Referral__c = referrals[0].Id,
            Status = 'None',
            FHIR_Status__c = 'BOOKED',
            FHIR_Version__c = '1',
            SchedStartTime = Datetime.now().addDays(2),
            SchedEndTime = Datetime.now().addDays(2).addHours(1)
        );
        insert appt;
    }

    // =========================================================================
    // HELPER METHODS
    // =========================================================================

    private static RestResponse invokeGet(String uri, Map<String, String> queryParams) {
        RestRequest req = new RestRequest();
        req.requestURI = uri;
        req.httpMethod = 'GET';
        if (queryParams != null) {
            req.params.putAll(queryParams);
        }
        RestResponse res = new RestResponse();
        RestContext.request = req;
        RestContext.response = res;

        CareMateGateway.handleGet();
        return res;
    }

    private static RestResponse invokePost(String uri, String jsonBody) {
        RestRequest req = new RestRequest();
        req.requestURI = uri;
        req.httpMethod = 'POST';
        req.requestBody = String.isNotBlank(jsonBody) ? Blob.valueOf(jsonBody) : Blob.valueOf('');
        RestResponse res = new RestResponse();
        RestContext.request = req;
        RestContext.response = res;

        CareMateGateway.handlePost();
        return res;
    }

    // =========================================================================
    // GET ENDPOINT TESTS
    // =========================================================================

    @IsTest
    static void testGetReferralById_SuccessAndNotFound() {
        Test.startTest();
        RestResponse resOk = invokeGet('/services/apexrest/referrals/REF-1001', null);
        RestResponse resNotFound = invokeGet('/services/apexrest/referrals/REF-UNKNOWN', null);
        Test.stopTest();

        System.assertEquals(200, resOk.statusCode, 'Should return 200 for existing referral');
        CareMateGateway.ReferralResponse parsed = (CareMateGateway.ReferralResponse)
            JSON.deserialize(resOk.responseBody.toString(), CareMateGateway.ReferralResponse.class);
        System.assertEquals('REF-1001', parsed.referral_ref);
        System.assertEquals('PAT-1001', parsed.patient_ref);

        System.assertEquals(404, resNotFound.statusCode, 'Should return 404 for unknown referral');
    }

    @IsTest
    static void testGetReferralsList_SuccessAndPagination() {
        String updatedSince = Datetime.now().addHours(-1).formatGmt('yyyy-MM-dd\'T\'HH:mm:ss\'Z\'');

        Test.startTest();
        RestResponse page1Res = invokeGet('/services/apexrest/referrals', new Map<String, String>{
            'updated_since' => updatedSince,
            'limit' => '1',
            'status' => 'AWAITING_SCHEDULING,PATIENT_NOTIFIED'
        });

        System.assertEquals(200, page1Res.statusCode);
        CareMateGateway.ReferralListResponse page1 = (CareMateGateway.ReferralListResponse)
            JSON.deserialize(page1Res.responseBody.toString(), CareMateGateway.ReferralListResponse.class);
        System.assertEquals(1, page1.items.size());
        System.assertNotEquals(null, page1.next_cursor, 'Next cursor should be populated');

        RestResponse page2Res = invokeGet('/services/apexrest/referrals/', new Map<String, String>{
            'updated_since' => updatedSince,
            'limit' => '10',
            'cursor' => page1.next_cursor
        });
        Test.stopTest();

        System.assertEquals(200, page2Res.statusCode);
        CareMateGateway.ReferralListResponse page2 = (CareMateGateway.ReferralListResponse)
            JSON.deserialize(page2Res.responseBody.toString(), CareMateGateway.ReferralListResponse.class);
        System.assertEquals(1, page2.items.size());
        System.assertEquals(null, page2.next_cursor);
    }

    @IsTest
    static void testGetReferralsList_ValidationErrors() {
        String validIso = Datetime.now().addHours(-1).formatGmt('yyyy-MM-dd\'T\'HH:mm:ss\'Z\'');

        Test.startTest();
        RestResponse resMissing = invokeGet('/services/apexrest/referrals', new Map<String, String>());
        RestResponse resLimit = invokeGet('/services/apexrest/referrals', new Map<String, String>{
            'updated_since' => validIso,
            'limit' => '500'
        });
        RestResponse resBadCursor = invokeGet('/services/apexrest/referrals', new Map<String, String>{
            'updated_since' => validIso,
            'cursor' => 'not-valid-base64-json'
        });
        RestResponse resBadDate = invokeGet('/services/apexrest/referrals', new Map<String, String>{
            'updated_since' => 'invalid-date'
        });
        Test.stopTest();

        System.assertEquals(400, resMissing.statusCode);
        System.assertEquals(400, resLimit.statusCode);
        System.assertEquals(400, resBadCursor.statusCode);
        System.assertEquals(400, resBadDate.statusCode);
    }

    // =========================================================================
    // POST ROUTING & REFERRAL INGESTION TESTS
    // =========================================================================

    @IsTest
    static void testPostRouting_InvalidRoutes() {
        Test.startTest();
        RestResponse emptyRoute = invokePost('/', '{}');
        RestResponse unknownRoute = invokePost('/services/apexrest/unknown/endpoint', '{}');
        Test.stopTest();

        System.assertEquals(400, emptyRoute.statusCode);
        System.assertEquals(400, unknownRoute.statusCode);
    }

    @IsTest
    static void testReferralIngestion_CreateAndUpdateSuccess() {
        String createPayload = JSON.serialize(new Map<String, Object>{
            'patient' => new Map<String, Object>{
                'patient_ref' => 'PAT-NEW-01',
                'first_name' => 'Priya',
                'last_name' => 'Nair'
            },
            'referral' => new Map<String, Object>{
                'referral_ref' => 'REF-NEW-01',
                'status' => 'Active',
                'intent' => 'Order',
                'specialty_code' => 'ORTHO',
                'specialty_display' => 'Orthopedics',
                'priority' => 'Routine',
                'window_start' => '2026-12-05T00:00:00Z',
                'window_end' => '2026-12-20T00:00:00Z',
                'preferred_practitioner_ref' => 'PRAC-01'
            }
        });

        String updatePayload = JSON.serialize(new Map<String, Object>{
            'patient' => new Map<String, Object>{
                'patient_ref' => 'PAT-NEW-01',
                'first_name' => 'Priya',
                'last_name' => 'Menon'
            },
            'referral' => new Map<String, Object>{
                'referral_ref' => 'REF-NEW-01',
                'scheduling_status' => 'PATIENT_NOTIFIED'
            }
        });

        Test.startTest();
        RestResponse resCreate = invokePost('/services/apexrest/referrals', createPayload);
        RestResponse resUpdate = invokePost('/services/apexrest/referrals', updatePayload);
        Test.stopTest();

        System.assertEquals(200, resCreate.statusCode);
        CareMateGateway.ReferralIngestResponse createOut = (CareMateGateway.ReferralIngestResponse)
            JSON.deserialize(resCreate.responseBody.toString(), CareMateGateway.ReferralIngestResponse.class);
        System.assertEquals('AWAITING_SCHEDULING', createOut.scheduling_status);

        System.assertEquals(200, resUpdate.statusCode);
        CareMateGateway.ReferralIngestResponse updateOut = (CareMateGateway.ReferralIngestResponse)
            JSON.deserialize(resUpdate.responseBody.toString(), CareMateGateway.ReferralIngestResponse.class);
        System.assertEquals('PATIENT_NOTIFIED', updateOut.scheduling_status);
    }

    @IsTest
    static void testReferralIngestion_ValidationAndConflict() {
        Test.startTest();
        RestResponse resBadJson = invokePost('/services/apexrest/referrals', '{bad-json');
        RestResponse resMissingObj = invokePost('/services/apexrest/referrals', '{}');
        RestResponse resMissingPatRef = invokePost('/services/apexrest/referrals',
            '{"patient":{"last_name":"Doe"},"referral":{"referral_ref":"R1"}}');
        RestResponse resMissingLastName = invokePost('/services/apexrest/referrals',
            '{"patient":{"patient_ref":"P1"},"referral":{"referral_ref":"R1"}}');
        RestResponse resMissingRefId = invokePost('/services/apexrest/referrals',
            '{"patient":{"patient_ref":"P1","last_name":"Doe"},"referral":{}}');
        RestResponse resBadStatus = invokePost('/services/apexrest/referrals',
            '{"patient":{"patient_ref":"PAT-1001","last_name":"Sharma"},"referral":{"referral_ref":"REF-1001","scheduling_status":"BOGUS"}}');

        List<Account> bizAcc = [SELECT Id FROM Account WHERE FHIR_Patient_Id__c = 'PAT-BIZ-999'];
        RestResponse resConflict;
        if (!bizAcc.isEmpty()) {
            resConflict = invokePost('/services/apexrest/referrals',
                '{"patient":{"patient_ref":"PAT-BIZ-999","last_name":"Clinic"},"referral":{"referral_ref":"REF-BIZ"}}');
        }
        Test.stopTest();

        System.assertEquals(400, resBadJson.statusCode);
        System.assertEquals(400, resMissingObj.statusCode);
        System.assertEquals(400, resMissingPatRef.statusCode);
        System.assertEquals(400, resMissingLastName.statusCode);
        System.assertEquals(400, resMissingRefId.statusCode);
        System.assertEquals(400, resBadStatus.statusCode);
        if (resConflict != null) {
            System.assertEquals(409, resConflict.statusCode);
        }
    }

    // =========================================================================
    // POST /referrals/{id}/status TESTS
    // =========================================================================

    @IsTest
    static void testReferralStatus_NeedsStaffAndSnoozed() {
        String needsStaffBody = JSON.serialize(new Map<String, Object>{
            'event_id' => 'EVT-001',
            'status' => 'NEEDS_STAFF',
            'reason_code' => 'NO_SLOTS',
            'occurred_at' => '2026-12-01T10:00:00Z'
        });

        String snoozedBody = JSON.serialize(new Map<String, Object>{
            'event_id' => 'EVT-002',
            'status' => 'SNOOZED',
            'snooze_until' => '2026-12-10T10:00:00Z',
            'occurred_at' => '2026-12-01T10:05:00Z'
        });

        Test.startTest();
        RestResponse resStaff = invokePost('/services/apexrest/referrals/REF-1001/status', needsStaffBody);
        RestResponse resSnooze = invokePost('/services/apexrest/referrals/REF-1002/status', snoozedBody);
        Test.stopTest();

        System.assertEquals(200, resStaff.statusCode);
        CareMateGateway.StatusTransitionResponse staffOut = (CareMateGateway.StatusTransitionResponse)
            JSON.deserialize(resStaff.responseBody.toString(), CareMateGateway.StatusTransitionResponse.class);
        System.assertEquals('NEEDS_STAFF', staffOut.scheduling_status);
        System.assertNotEquals(null, staffOut.case_id, 'Staff escalation Case should be created');

        System.assertEquals(200, resSnooze.statusCode);
        CareMateGateway.StatusTransitionResponse snoozeOut = (CareMateGateway.StatusTransitionResponse)
            JSON.deserialize(resSnooze.responseBody.toString(), CareMateGateway.StatusTransitionResponse.class);
        System.assertEquals('SNOOZED', snoozeOut.scheduling_status);
        System.assertNotEquals(null, snoozeOut.snooze_until);
    }

    @IsTest
    static void testReferralStatus_Errors() {
        Test.startTest();
        RestResponse r1 = invokePost('/services/apexrest/referrals/REF-1001/status', '{bad');
        RestResponse r2 = invokePost('/services/apexrest/referrals/REF-1001/status', '{"event_id":"1"}');
        RestResponse r3 = invokePost('/services/apexrest/referrals/REF-1001/status',
            '{"event_id":"1","status":"BOOKED","occurred_at":"bad-time"}');
        RestResponse r4 = invokePost('/services/apexrest/referrals/REF-1001/status',
            '{"event_id":"1","status":"INVALID_STATE","occurred_at":"2026-12-01T10:00:00Z"}');
        RestResponse r5 = invokePost('/services/apexrest/referrals/REF-1001/status',
            '{"event_id":"1","status":"NEEDS_STAFF","occurred_at":"2026-12-01T10:00:00Z"}');
        RestResponse r6 = invokePost('/services/apexrest/referrals/REF-1001/status',
            '{"event_id":"1","status":"NEEDS_STAFF","reason_code":"BAD_REASON","occurred_at":"2026-12-01T10:00:00Z"}');
        RestResponse r7 = invokePost('/services/apexrest/referrals/REF-1001/status',
            '{"event_id":"1","status":"SNOOZED","occurred_at":"2026-12-01T10:00:00Z"}');
        RestResponse r8 = invokePost('/services/apexrest/referrals/REF-404/status',
            '{"event_id":"1","status":"BOOKED","occurred_at":"2026-12-01T10:00:00Z"}');
        Test.stopTest();

        System.assertEquals(400, r1.statusCode);
        System.assertEquals(400, r2.statusCode);
        System.assertEquals(400, r3.statusCode);
        System.assertEquals(409, r4.statusCode);
        System.assertEquals(400, r5.statusCode);
        System.assertEquals(400, r6.statusCode);
        System.assertEquals(400, r7.statusCode);
        System.assertEquals(404, r8.statusCode);
    }

    // =========================================================================
    // POST /referrals/{id}/booking TESTS
    // =========================================================================

    @IsTest
    static void testBooking_UpdateExistingSuccess() {
        // Updates APPT-1001 (which already has ParentRecordId set in @TestSetup)
        String updateBooking = JSON.serialize(new Map<String, Object>{
            'appointment_ref' => 'APPT-1001',
            'appointment_start' => '2026-12-05T10:00:00Z',
            'appointment_end' => '2026-12-05T10:30:00Z',
            'practitioner_ref' => 'Dr. Nair',
            'location' => 'Kochi Main Clinic',
            'fhir_version' => '2',
            'visit_type' => 'Consultation'
        });

        Test.startTest();
        RestResponse resUpdate = invokePost('/services/apexrest/referrals/REF-1001/booking', updateBooking);
        Test.stopTest();

        System.assertEquals(200, resUpdate.statusCode);
        CareMateGateway.BookingResponse bookOut = (CareMateGateway.BookingResponse)
            JSON.deserialize(resUpdate.responseBody.toString(), CareMateGateway.BookingResponse.class);
        System.assertEquals('APPT-1001', bookOut.appointment_ref);
        System.assertEquals('BOOKED', bookOut.appointment_status);

        List<CareServiceVisit> visits = [
            SELECT Id, VisitType FROM CareServiceVisit WHERE VisitId = :bookOut.appointment_sf_id
        ];
        System.assertEquals(1, visits.size(), 'CareServiceVisit should be upserted');
    }

    @IsTest
    static void testBooking_Errors() {
        Test.startTest();
        RestResponse r1 = invokePost('/services/apexrest/referrals/REF-1001/booking', '{bad');
        RestResponse r2 = invokePost('/services/apexrest/referrals/REF-1001/booking', '{"appointment_ref":"A1"}');
        RestResponse r3 = invokePost('/services/apexrest/referrals/REF-1001/booking',
            '{"appointment_ref":"A1","appointment_start":"bad","appointment_end":"bad"}');
        RestResponse r4 = invokePost('/services/apexrest/referrals/REF-1001/booking',
            '{"appointment_ref":"A1","appointment_start":"2026-12-05T10:00:00Z","appointment_end":"2026-12-05T09:00:00Z"}');
        RestResponse r5 = invokePost('/services/apexrest/referrals/REF-UNKNOWN/booking',
            '{"appointment_ref":"A1","appointment_start":"2026-12-05T09:00:00Z","appointment_end":"2026-12-05T10:00:00Z"}');
        Test.stopTest();

        System.assertEquals(400, r1.statusCode);
        System.assertEquals(400, r2.statusCode);
        System.assertEquals(400, r3.statusCode);
        System.assertEquals(400, r4.statusCode);
        System.assertEquals(404, r5.statusCode);
    }

    // =========================================================================
    // POST /appointments/{id}/status TESTS
    // =========================================================================

    @IsTest
    static void testAppointmentStatus_VersionIdempotencyAndStatusMapping() {
        Test.startTest();
        RestResponse resIgnore = invokePost('/services/apexrest/appointments/APPT-1001/status',
            '{"status":"ARRIVED","fhir_version":"1"}');
        RestResponse resArrived = invokePost('/services/apexrest/appointments/APPT-1001/status',
            '{"status":"ARRIVED","fhir_version":"2"}');
        RestResponse resFulfilled = invokePost('/services/apexrest/appointments/APPT-1001/status',
            '{"status":"FULFILLED","fhir_version":"3"}');
        RestResponse resCancelled = invokePost('/services/apexrest/appointments/APPT-1001/status',
            '{"status":"CANCELLED","fhir_version":"4"}');
        Test.stopTest();

        System.assertEquals(200, resIgnore.statusCode);
        CareMateGateway.AppointmentStatusResponse ignoreOut = (CareMateGateway.AppointmentStatusResponse)
            JSON.deserialize(resIgnore.responseBody.toString(), CareMateGateway.AppointmentStatusResponse.class);
        System.assertEquals(true, ignoreOut.ignored);

        System.assertEquals(200, resArrived.statusCode);
        System.assertEquals(200, resFulfilled.statusCode);
        System.assertEquals(200, resCancelled.statusCode);

        ClinicalServiceRequest updatedCsr = [
            SELECT Scheduling_Status__c FROM ClinicalServiceRequest WHERE FHIR_ServiceRequest_Id__c = 'REF-1001'
        ];
        System.assertEquals('REOPENED', updatedCsr.Scheduling_Status__c);
    }

    @IsTest
    static void testAppointmentStatus_ErrorsAndUnlinkedReferral() {
        Account patient = [SELECT Id FROM Account WHERE FHIR_Patient_Id__c = 'PAT-1001' LIMIT 1];

        insert new ServiceAppointment(
            ParentRecordId = patient.Id,
            FHIR_Appointment_Id__c = 'APPT-UNLINKED',
            Status = 'None',
            FHIR_Version__c = '1'
        );

        Test.startTest();
        RestResponse r1 = invokePost('/services/apexrest/appointments/APPT-1001/status', '{bad');
        RestResponse r2 = invokePost('/services/apexrest/appointments/APPT-1001/status', '{"status":"ARRIVED"}');
        RestResponse r3 = invokePost('/services/apexrest/appointments/APPT-1001/status',
            '{"status":"UNKNOWN_STATUS","fhir_version":"2"}');
        RestResponse r4 = invokePost('/services/apexrest/appointments/APPT-1001/status',
            '{"status":"ARRIVED","fhir_version":"abc"}');
        RestResponse r5 = invokePost('/services/apexrest/appointments/APPT-1001/status',
            '{"status":"ARRIVED","fhir_version":"-1"}');
        RestResponse r6 = invokePost('/services/apexrest/appointments/APPT-404/status',
            '{"status":"ARRIVED","fhir_version":"2"}');
        RestResponse r7 = invokePost('/services/apexrest/appointments/APPT-UNLINKED/status',
            '{"status":"ARRIVED","fhir_version":"2"}');
        Test.stopTest();

        System.assertEquals(400, r1.statusCode);
        System.assertEquals(400, r2.statusCode);
        System.assertEquals(400, r3.statusCode);
        System.assertEquals(400, r4.statusCode);
        System.assertEquals(400, r5.statusCode);
        System.assertEquals(404, r6.statusCode);
        System.assertEquals(409, r7.statusCode);
    }
}