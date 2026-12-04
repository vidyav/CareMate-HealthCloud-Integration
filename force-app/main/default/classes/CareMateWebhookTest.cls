@IsTest
private class CareMateWebhookTest {

    private class CareMateWebhookMock implements HttpCalloutMock {
        public Integer statusCode;
        public String responseBody;
        public HttpRequest capturedRequest;

        public CareMateWebhookMock(Integer statusCode, String responseBody) {
            this.statusCode = statusCode;
            this.responseBody = responseBody;
        }

        public HttpResponse respond(HttpRequest req) {
            this.capturedRequest = req;
            HttpResponse res = new HttpResponse();
            res.setStatusCode(this.statusCode);
            res.setBody(this.responseBody);
            return res;
        }
    }

    private static CareMate_Referral_Event__e buildSampleEvent() {
        return new CareMate_Referral_Event__e(
            Escalation_Reason__c          = 'Urgent Clinical Review',
            Appointment_Ref__c            = 'APT-1001',
            Window_End__c                 = Date.today().addDays(2),
            Patient_Ref__c                = 'PAT-9988',
            Specialty_Display__c          = 'Cardiology',
            Preferred_Practitioner_Ref__c = 'PRAC-442',
            Priority__c                   = 'High',
            Window_Start__c               = Date.today().addDays(1),
            Banner_Seen_At__c             = DateTime.now(),
            Occurred_At__c                = DateTime.now(),
            Referral_Ref__c               = 'REF-5544',
            Specialty_Code__c             = 'CARD',
            Scheduling_Status__c          = 'Pending',
            Escalated_At__c               = DateTime.now(),
            Snooze_Until__c               = DateTime.now().addHours(4),
            Appointment_Start__c          = DateTime.now().addDays(1).addHours(2)
        );
    }

    @IsTest
    static void testTriggerEnqueuesQueueable() {
        Test.setMock(HttpCalloutMock.class, new CareMateWebhookMock(200, '{"status":"received"}'));

        Test.startTest();
        Database.SaveResult sr = EventBus.publish(buildSampleEvent());
        System.assertEquals(true, sr.isSuccess(), 'Platform event should publish successfully');
        Test.stopTest();

        // Verify the trigger enqueued and completed CareMateWebhookQueueable
        List<AsyncApexJob> jobs = [
            SELECT Id, Status
            FROM AsyncApexJob
            WHERE JobType = 'Queueable'
              AND ApexClass.Name = 'CareMateWebhookQueueable'
        ];
        System.assertEquals(1, jobs.size(), 'Trigger should enqueue CareMateWebhookQueueable');
    }

    @IsTest
    static void testQueueableSuccessCallout() {
        CareMateWebhookMock mock = new CareMateWebhookMock(200, '{"status":"received"}');
        Test.setMock(HttpCalloutMock.class, mock);

        List<CareMate_Referral_Event__e> events = new List<CareMate_Referral_Event__e>{
            buildSampleEvent()
        };

        Test.startTest();
        System.enqueueJob(new CareMateWebhookQueueable(events));
        Test.stopTest();

        // Verify HTTP callout details
        System.assertNotEquals(null, mock.capturedRequest, 'HTTP request should have been sent');
        System.assertEquals('callout:CareMate_Webhook/events', mock.capturedRequest.getEndpoint());
        System.assertEquals('POST', mock.capturedRequest.getMethod());
        System.assertEquals('application/json', mock.capturedRequest.getHeader('Content-Type'));
        System.assertNotEquals(null, mock.capturedRequest.getHeader('X-CareMate-Event-Id'));

        // Verify HMAC-SHA256 signature calculation matches secret '123'
        String ts = mock.capturedRequest.getHeader('X-CareMate-Timestamp');
        String body = mock.capturedRequest.getBody();
        String actualSignature = mock.capturedRequest.getHeader('X-CareMate-Signature');

        Blob expectedMac = Crypto.generateMac('hmacSHA256', Blob.valueOf(ts + '.' + body), Blob.valueOf('123'));
        String expectedSignature = 'v1=' + EncodingUtil.convertToHex(expectedMac);
        System.assertEquals(expectedSignature, actualSignature, 'HMAC signature must match expected hash');

        // Verify payload fields
        Map<String, Object> parsedBody = (Map<String, Object>) JSON.deserializeUntyped(body);
        System.assertEquals('APT-1001', parsedBody.get('Appointment_Ref'));
        System.assertEquals('PAT-9988', parsedBody.get('Patient_Ref'));
        System.assertEquals('Cardiology', parsedBody.get('Specialty_Display'));
    }

    @IsTest
    static void testQueueableHttpErrorResponse() {
        CareMateWebhookMock mock = new CareMateWebhookMock(500, '{"error":"Internal Server Error"}');
        Test.setMock(HttpCalloutMock.class, mock);

        List<CareMate_Referral_Event__e> events = new List<CareMate_Referral_Event__e>{
            buildSampleEvent()
        };

        Test.startTest();
        System.enqueueJob(new CareMateWebhookQueueable(events));
        Test.stopTest();

        System.assertNotEquals(null, mock.capturedRequest, 'HTTP request should execute even when returning 500');
    }
}