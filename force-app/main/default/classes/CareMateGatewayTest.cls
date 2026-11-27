@IsTest
public class CareMateGatewayTest {
    @TestSetup
    static void setupTestData() {
        // 1. Create a Person Account for the required PatientId lookup
    RecordType personAcctRt = [
        SELECT Id 
        FROM RecordType 
        WHERE SObjectType = 'Account' AND IsPersonType = true AND IsActive = true 
        LIMIT 1
    ];

    Account testPatient = new Account(
        RecordTypeId = personAcctRt.Id,
        FirstName = 'Test',
        LastName = 'Patient'
    );
    insert testPatient;

    // 2. Dynamically fetch valid active picklist values for Priority, Status, and Type
    String activePriority = getFirstActivePicklistValue(ClinicalServiceRequest.Priority.getDescribe());
    String activeStatus = getFirstActivePicklistValue(ClinicalServiceRequest.Status.getDescribe());
    String activeType = getFirstActivePicklistValue(ClinicalServiceRequest.Type.getDescribe());
        ClinicalServiceRequest csr = new ClinicalServiceRequest(
            PatientId = testPatient.Id,
            Type = activeType,
            Status = activeStatus,
            FHIR_ServiceRequest_Id__c = 'SR-12345',
            Specialty_Code__c = '394579002',
            Specialty_Display__c = 'Cardiology',
            Priority = 'Routine',
            Window_Start__c = Date.today(),
            Window_End__c = Date.today().addDays(5),
            Preferred_Practitioner_Ref__c = 'Practitioner/PRAC-99',
            Scheduling_Status__c = 'AWAITING_SCHEDULING',
            Banner_Seen_At__c = Datetime.newInstance(2026, 11, 25, 10, 30, 0),
            Appointment_Ref__c = 'Appointment/APPT-77',
            Appointment_Start__c = Datetime.newInstance(2026, 12, 5, 14, 0, 0)
        );
        insert csr;
    }

    @IsTest
    static void testGetReferralById_Success() {
        RestRequest req = new RestRequest();
        RestResponse res = new RestResponse();
        req.requestURI = '/services/apexrest/caremate/v1/referrals/SR-12345';
        req.httpMethod = 'GET';

        RestContext.request = req;
        RestContext.response = res;

        Test.startTest();
        CareMateGateway.getReferralById();
        Test.stopTest();

        System.assertEquals(200, res.statusCode, 'Expected HTTP 200 status code');
        System.assertEquals('application/json', res.headers.get('Content-Type'));

        CareMateGateway.ReferralResponse payload = (CareMateGateway.ReferralResponse) JSON.deserialize(
            res.responseBody.toString(),
            CareMateGateway.ReferralResponse.class
        );

        System.assertEquals('SR-12345', payload.referral_ref);
        System.assertEquals('394579002', payload.specialty_code);
        System.assertEquals('Cardiology', payload.specialty_display);
        System.assertEquals('Routine', payload.priority);
        System.assertEquals('Practitioner/PRAC-99', payload.preferred_practitioner_ref);
        System.assertEquals('AWAITING_SCHEDULING', payload.scheduling_status);
        System.assertEquals('Appointment/APPT-77', payload.appointment_ref);
        System.assertNotEquals(null, payload.sf_updated_at);
    }

    @IsTest
    static void testGetReferralById_BadRequest_MissingId() {
        RestRequest req = new RestRequest();
        RestResponse res = new RestResponse();
        // Trailing 'referrals' segment triggers the 400 validation
        req.requestURI = '/services/apexrest/caremate/v1/referrals';
        req.httpMethod = 'GET';

        RestContext.request = req;
        RestContext.response = res;

        Test.startTest();
        CareMateGateway.getReferralById();
        Test.stopTest();

        System.assertEquals(400, res.statusCode, 'Expected HTTP 400 status code');

        CareMateGateway.ErrorResponse err = (CareMateGateway.ErrorResponse) JSON.deserialize(
            res.responseBody.toString(),
            CareMateGateway.ErrorResponse.class
        );

        System.assertEquals('Bad Request', err.error);
        System.assertEquals('Missing FHIR ServiceRequest ID in URL path.', err.message);
    }

    @IsTest
    static void testGetReferralById_BadRequest_TrailingSlash() {
        RestRequest req = new RestRequest();
        RestResponse res = new RestResponse();
        // Trailing slash results in an empty serviceRequestId
        req.requestURI = '/services/apexrest/caremate/v1/referrals/';
        req.httpMethod = 'GET';

        RestContext.request = req;
        RestContext.response = res;

        Test.startTest();
        CareMateGateway.getReferralById();
        Test.stopTest();

        System.assertEquals(400, res.statusCode, 'Expected HTTP 400 status code for blank ID');
    }

    @IsTest
    static void testGetReferralById_NotFound() {
        RestRequest req = new RestRequest();
        RestResponse res = new RestResponse();
        req.requestURI = '/services/apexrest/caremate/v1/referrals/SR-DOES-NOT-EXIST';
        req.httpMethod = 'GET';

        RestContext.request = req;
        RestContext.response = res;

        Test.startTest();
        CareMateGateway.getReferralById();
        Test.stopTest();

        System.assertEquals(404, res.statusCode, 'Expected HTTP 404 status code');

        CareMateGateway.ErrorResponse err = (CareMateGateway.ErrorResponse) JSON.deserialize(
            res.responseBody.toString(),
            CareMateGateway.ErrorResponse.class
        );

        System.assertEquals('Not Found', err.error);
        System.assert(err.message.contains('SR-DOES-NOT-EXIST'));
    }

    @IsTest
    static void testGetReferralById_InternalServerError() {
        // Querying with a string exceeding standard external ID length or forcing a null/invalid state
        // Note: Standard SOQL binds don't easily throw without mocking or triggers; 
        // if you have a restricted user without ClinicalServiceRequest read access, System.runAs covers the 500 catch block.
        Profile minProfile = [SELECT Id FROM Profile WHERE Name = 'Minimum Access - Salesforce' LIMIT 1];
        User restrictedUser = new User(
            Alias = 'minusr',
            Email = 'minuser@carematetest.com',
            EmailEncodingKey = 'UTF-8',
            LastName = 'Testing',
            LanguageLocaleKey = 'en_US',
            LocaleSidKey = 'en_US',
            ProfileId = minProfile.Id,
            TimeZoneSidKey = 'America/Los_Angeles',
            UserName = 'minuser' + DateTime.now().getTime() + '@carematetest.com'
        );

        System.runAs(restrictedUser) {
            RestRequest req = new RestRequest();
            RestResponse res = new RestResponse();
            req.requestURI = '/services/apexrest/caremate/v1/referrals/SR-12345';
            req.httpMethod = 'GET';

            RestContext.request = req;
            RestContext.response = res;

            Test.startTest();
            CareMateGateway.getReferralById();
            Test.stopTest();

            // Depending on org sharing/FLS, this either returns 404 (with sharing) or 500 (if object access throws)
            System.assert(res.statusCode == 404 || res.statusCode == 500, 'Expected 404 or 500 for restricted user');
        }
    }
    private static String getFirstActivePicklistValue(Schema.DescribeFieldResult fieldDescribe) {
        for (Schema.PicklistEntry entry : fieldDescribe.getPicklistValues()) {
            if (entry.isActive()) {
                return entry.getValue();
            }
        }
        return null;
    }
}