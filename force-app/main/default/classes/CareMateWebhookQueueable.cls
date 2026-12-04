public class CareMateWebhookQueueable implements Queueable, Database.AllowsCallouts {

    @TestVisible private static Integer enqueueCount = 0;
    private List<CareMate_Referral_Event__e> events;
    
    public CareMateWebhookQueueable(List<CareMate_Referral_Event__e> events) {
        this.events = events;
        enqueueCount++;
    }

    public void execute(QueueableContext context) {
        // Store endpoint & secret in Custom Metadata / Named Credential in production
        String endpointUrl = 'callout:CareMate_Webhook/events';
        String secret = '123';

        for (CareMate_Referral_Event__e evt : events) {
            String eventId = String.isNotBlank(evt.EventUuid) ? evt.EventUuid : UUID.randomUUID().toString();
            Map<String, Object> payload = new Map<String, Object>{
                'Event_Id'          => eventId,
                'Escalation_Reason'   => evt.Escalation_Reason__c,
                'Appointment_Ref' => evt.Appointment_Ref__c,
                'Window_End'     => evt.Window_End__c,
                'Patient_Ref' => evt.Patient_Ref__c,
                'Specialty_Display' => evt.Specialty_Display__c,
                'Preferred_Practitioner_Ref' => evt.Preferred_Practitioner_Ref__c,
                'Priority' => evt.Priority__c,
                'Window_Start' => evt.Window_Start__c,
                'Banner_Seen_At' => evt.Banner_Seen_At__c,
                'Occurred_At' => evt.Occurred_At__c,
                'Referral_Ref' => evt.Referral_Ref__c,
                'Specialty_Code' => evt.Specialty_Code__c,
                'Scheduling_Status' => evt.Scheduling_Status__c,
                'Escalated_At' => evt.Escalated_At__c,
                'Snooze_Until' => evt.Snooze_Until__c,
                'Appointment_Start' => evt.Appointment_Start__c
             };

            String body = JSON.serialize(payload);
            String ts = String.valueOf(DateTime.now().getTime() / 1000);
            Blob mac = Crypto.generateMac('hmacSHA256', Blob.valueOf(ts + '.' + body), Blob.valueOf(secret));
            String signature = 'v1=' + EncodingUtil.convertToHex(mac);

            HttpRequest req = new HttpRequest();
            req.setEndpoint(endpointUrl);
            req.setMethod('POST');
            req.setHeader('Content-Type', 'application/json');
            req.setHeader('X-CareMate-Event-Id', eventId);
            req.setHeader('X-CareMate-Timestamp', ts);
            req.setHeader('X-CareMate-Signature', signature);
            req.setBody(body);
            req.setTimeout(15000);

            Http http = new Http();
            HttpResponse res = http.send(req);

            if (res.getStatusCode() < 200 || res.getStatusCode() >= 300) {
                System.debug(LoggingLevel.ERROR, 'CareMate webhook failed [' + res.getStatusCode() + ']: ' + res.getBody());
            }
        }
    }
}