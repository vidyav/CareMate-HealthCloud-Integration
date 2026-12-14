@IsTest
private class CareMateWebhookTest {

    private static final String TEST_SECRET = 'super-secret-caremate-key-123';

    private class MockWebhookResponse implements HttpCalloutMock {
        private final List<Integer> statusCodes;
        private final Boolean throwException;
        private Integer callIndex = 0;

        public final List<String> capturedEventIds = new List<String>();
        public final List<String> capturedTimestamps = new List<String>();
        public final List<String> capturedSignatures = new List<String>();
        public final List<String> capturedBodies = new List<String>();

        public MockWebhookResponse(List<Integer> statusCodes, Boolean throwException) {
            this.statusCodes = statusCodes;
            this.throwException = throwException;
        }

        public HttpResponse respond(HttpRequest req) {
            if (throwException) {
                throw new CalloutException('Simulated network timeout');
            }

            capturedEventIds.add(req.getHeader('X-CareMate-Event-Id'));
            capturedTimestamps.add(req.getHeader('X-CareMate-Timestamp'));
            capturedSignatures.add(req.getHeader('X-CareMate-Signature'));
            capturedBodies.add(req.getBody());

            Integer code = (statusCodes != null && callIndex < statusCodes.size())
                ? statusCodes[callIndex]
                : 200;
            callIndex++;

            HttpResponse res = new HttpResponse();
            res.setStatusCode(code);
            res.setHeader('Content-Type', 'application/json');
            res.setBody(code >= 200 && code < 300
                ? '{"status":"accepted"}'
                : '{"error":"transient"}');
            return res;
        }
    }

    private static CareMate_Referral_Event__e buildSampleEvent(String refCode, String status, Datetime occurredAt) {
        return new CareMate_Referral_Event__e(
            Referral_Ref__c = refCode,
            Scheduling_Status__c = status,
            Occurred_At__c = occurredAt,
            Patient_Ref__c = 'PAT-1001',
            Priority__c = 'urgent',
            Specialty_Code__c = 'ORTHO',
            Specialty_Display__c = 'Orthopedics',
            Window_Start__c = Date.newInstance(2026, 12, 11),
            Window_End__c = Date.newInstance(2026, 12, 15),
            Escalation_Reason__c = null,
            Appointment_Ref__c = null,
            Preferred_Practitioner_Ref__c = 'PRAC-55',
            Banner_Seen_At__c = null,
            Escalated_At__c = null,
            Snooze_Until__c = null,
            Appointment_Start__c = null,
            Reopen_Reason__c = null
        );
    }

    private static String expectedSignature(String secret, String timestamp, String rawBody) {
        Blob mac = Crypto.generateMac(
            'hmacSHA256',
            Blob.valueOf(timestamp + '.' + rawBody),
            Blob.valueOf(secret)
        );
        return 'v1=' + EncodingUtil.convertToHex(mac).toLowerCase();
    }

    @IsTest
    static void testSuccessfulCalloutAndValidHmacSignature() {
        CareMateWebhookQueueable.testSecretOverride = TEST_SECRET;
        CareMateWebhookQueueable.enqueueCount = 0;
        CareMateWebhookQueueable.lastChainedBatch = null;

        MockWebhookResponse mock = new MockWebhookResponse(new List<Integer>{ 200 }, false);
        Test.setMock(HttpCalloutMock.class, mock);

        Datetime occurred = Datetime.newInstanceGmt(2026, 12, 10, 12, 0, 0);
        CareMate_Referral_Event__e evt = buildSampleEvent('REF-001', 'awaiting_scheduling', occurred);

        Test.startTest();
        System.enqueueJob(new CareMateWebhookQueueable(new List<CareMate_Referral_Event__e>{ evt }));
        Test.stopTest();

        System.assertEquals(1, mock.capturedBodies.size(), 'Expected exactly one callout');
        String sentBody = mock.capturedBodies[0];
        String sentTs = mock.capturedTimestamps[0];
        String sentSig = mock.capturedSignatures[0];
        String sentEventId = mock.capturedEventIds[0];

        Long expectedEpoch = occurred.getTime() / 1000L;
        System.assertEquals('REF-001:awaiting_scheduling:' + expectedEpoch, sentEventId);
        System.assert(sentSig.startsWith('v1='), 'Signature must start with v1=');
        System.assertEquals(
            expectedSignature(TEST_SECRET, sentTs, sentBody),
            sentSig,
            'Signature must match HMAC-SHA256(timestamp.rawBody) in lowercase hex'
        );

        Map<String, Object> parsedBody = (Map<String, Object>) JSON.deserializeUntyped(sentBody);
        System.assertEquals(sentEventId, parsedBody.get('event_id'));
        System.assertEquals(expectedEpoch, Long.valueOf(String.valueOf(parsedBody.get('occurred_at'))));
        System.assertEquals('REF-001', parsedBody.get('referral_ref'));
        System.assertEquals('awaiting_scheduling', parsedBody.get('scheduling_status'));
        System.assertEquals(null, CareMateWebhookQueueable.lastChainedBatch, 'No retry should be queued on 200');
    }

    @IsTest
    static void testRetryableErrorRetainsEventIdAndBody() {
        CareMateWebhookQueueable.testSecretOverride = TEST_SECRET;
        CareMateWebhookQueueable.lastChainedBatch = null;

        MockWebhookResponse mock = new MockWebhookResponse(new List<Integer>{ 503 }, false);
        Test.setMock(HttpCalloutMock.class, mock);

        Datetime occurred = Datetime.newInstanceGmt(2026, 12, 10, 14, 30, 0);
        CareMate_Referral_Event__e evt = buildSampleEvent('REF-002', 'needs_staff', occurred);

        Test.startTest();
        System.enqueueJob(new CareMateWebhookQueueable(new List<CareMate_Referral_Event__e>{ evt }));
        Test.stopTest();

        System.assertEquals(1, mock.capturedBodies.size());
        System.assertNotEquals(null, CareMateWebhookQueueable.lastChainedBatch, 'Failed callout should queue retry');
        System.assertEquals(1, CareMateWebhookQueueable.lastChainedBatch.size());

        CareMateWebhookQueueable.Delivery retried = CareMateWebhookQueueable.lastChainedBatch[0];
        System.assertEquals(1, retried.attempts);
        System.assertEquals(503, retried.lastStatus);
        System.assertNotEquals(null, retried.notBefore);
        System.assertEquals(mock.capturedEventIds[0], retried.eventId, 'event_id must be retained on retry');
        System.assertEquals(mock.capturedBodies[0], retried.body, 'Serialized body (including occurred_at) must be retained');
    }

    @IsTest
    static void testCalloutExceptionTriggersRetry() {
        CareMateWebhookQueueable.testSecretOverride = TEST_SECRET;
        CareMateWebhookQueueable.lastChainedBatch = null;

        MockWebhookResponse mock = new MockWebhookResponse(null, true);
        Test.setMock(HttpCalloutMock.class, mock);

        CareMate_Referral_Event__e evt = buildSampleEvent(
            'REF-003',
            'booked',
            Datetime.newInstanceGmt(2026, 12, 10, 15, 0, 0)
        );

        Test.startTest();
        System.enqueueJob(new CareMateWebhookQueueable(new List<CareMate_Referral_Event__e>{ evt }));
        Test.stopTest();

        System.assertNotEquals(null, CareMateWebhookQueueable.lastChainedBatch);
        System.assertEquals(1, CareMateWebhookQueueable.lastChainedBatch[0].attempts);
        System.assert(
            CareMateWebhookQueueable.lastChainedBatch[0].lastError.contains('Simulated network timeout')
        );
    }

    @IsTest
    static void testNonRetryableClientErrorDoesNotRetry() {
        CareMateWebhookQueueable.testSecretOverride = TEST_SECRET;
        CareMateWebhookQueueable.lastChainedBatch = null;

        MockWebhookResponse mock = new MockWebhookResponse(new List<Integer>{ 400 }, false);
        Test.setMock(HttpCalloutMock.class, mock);

        CareMate_Referral_Event__e evt = buildSampleEvent(
            'REF-004',
            'cancelled',
            Datetime.newInstanceGmt(2026, 12, 10, 16, 0, 0)
        );

        Test.startTest();
        System.enqueueJob(new CareMateWebhookQueueable(new List<CareMate_Referral_Event__e>{ evt }));
        Test.stopTest();

        System.assertEquals(1, mock.capturedBodies.size());
        System.assertEquals(null, CareMateWebhookQueueable.lastChainedBatch, '400 should not be retried');
    }

    @IsTest
    static void testBackoffCap() {
        System.assertEquals(1, CareMateWebhookQueueable.backoffMinutes(1));
        System.assertEquals(2, CareMateWebhookQueueable.backoffMinutes(2));
        System.assertEquals(4, CareMateWebhookQueueable.backoffMinutes(3));
        System.assertEquals(8, CareMateWebhookQueueable.backoffMinutes(4));
        System.assertEquals(10, CareMateWebhookQueueable.backoffMinutes(5));
        System.assertEquals(10, CareMateWebhookQueueable.backoffMinutes(10));
    }
}