public class CareMateWebhookQueueable implements Queueable, Database.AllowsCallouts {

    @TestVisible private static Integer enqueueCount = 0;
    @TestVisible private static List<Delivery> lastChainedBatch;

    @TestVisible private static final Integer MAX_ATTEMPTS = 5;
    // 5 callouts x 15s timeout = 75s, safely under the 120s total callout time per transaction
    private static final Integer MAX_CALLOUTS_PER_JOB = 5;
    private static final Integer CALLOUT_TIMEOUT_MS = 15000;
    private static final Integer MAX_DELAY_MINUTES = 10;
    private static final Integer MAX_LOG_TEXT = 32000; // fits a Long Text Area(32768)
    private static final Set<Integer> RETRYABLE_STATUS = new Set<Integer>{ 408, 425, 429, 500, 502, 503, 504 };

    /**
     * One webhook delivery. The serialized JSON body, event_id, and occurred_at are built once
     * so every retry sends an identical payload and event identifier.
     */
    public class Delivery {
        public String eventId;
        public String body;
        public Integer attempts = 0;
        public Datetime notBefore;
        public Integer lastStatus;
        public String lastError;

        public Delivery(String eventId, String body) {
            this.eventId = eventId;
            this.body = body;
        }
    }

    private List<Delivery> deliveries;

    // Called from the platform event trigger
    public CareMateWebhookQueueable(List<CareMate_Referral_Event__e> events) {
        this(buildDeliveries(events));
    }

    // Used for retries / chaining
    @TestVisible
    private CareMateWebhookQueueable(List<Delivery> deliveries) {
        this.deliveries = deliveries;
        enqueueCount++;
    }

    // ------------------------------------------------------------------
    // Execution
    // ------------------------------------------------------------------
    public void execute(QueueableContext context) {
        String secret = getSecret();
        Datetime now = Datetime.now();
        String jobId = context != null ? String.valueOf(context.getJobId()) : null;

        List<Delivery> pending = new List<Delivery>();
        List<Delivery> deadLetters = new List<Delivery>();
        List<CareMate_Webhook_Log__c> logs = new List<CareMate_Webhook_Log__c>();
        Integer sentThisJob = 0;

        for (Delivery d : deliveries) {
            Boolean notDueYet = d.notBefore != null && d.notBefore > now;
            Boolean outOfBudget = sentThisJob >= MAX_CALLOUTS_PER_JOB
                || Limits.getCallouts() >= Limits.getLimitCallouts();
            if (notDueYet || outOfBudget) {
                pending.add(d);
                continue;
            }

            sentThisJob++;
            d.attempts++;
            Boolean ok = false;
            Boolean retryable = false;

            CareMate_Webhook_Log__c log = new CareMate_Webhook_Log__c(
                Event_Id__c = d.eventId,
                Attempt__c = d.attempts,
                Job_Id__c = jobId,
                Request_Body__c = truncate(d.body)
            );

            try {
                HttpResponse res = send(d, secret);
                d.lastStatus = res.getStatusCode();
                String resBody = res.getBody();
                ok = d.lastStatus >= 200 && d.lastStatus < 300;
                retryable = RETRYABLE_STATUS.contains(d.lastStatus);
                if (!ok) {
                    d.lastError = resBody == null ? null : resBody.abbreviate(1000);
                }

                log.Status_Code__c = d.lastStatus;
                log.Response_Body__c = truncate(resBody);
                System.debug(LoggingLevel.INFO, 'CareMate webhook ' + d.eventId + ' -> HTTP '
                    + d.lastStatus + ' | ' + resBody);
            } catch (CalloutException e) {
                d.lastError = e.getMessage();
                retryable = true;
                log.Error__c = truncate(e.getMessage());
                System.debug(LoggingLevel.ERROR, 'CareMate webhook ' + d.eventId + ' callout exception: '
                    + e.getMessage());
            }

            log.Success__c = ok;
            logs.add(log);

            if (ok) {
                continue;
            }
            if (retryable && d.attempts < MAX_ATTEMPTS) {
                d.notBefore = Datetime.now().addMinutes(backoffMinutes(d.attempts));
                pending.add(d);
                System.debug(LoggingLevel.WARN, 'CareMate webhook ' + d.eventId + ' failed (attempt '
                    + d.attempts + '), retrying after ' + d.notBefore);
            } else {
                deadLetters.add(d);
                System.debug(LoggingLevel.ERROR, 'CareMate webhook ' + d.eventId + ' gave up after '
                    + d.attempts + ' attempt(s): ' + d.lastError);
            }
        }

        if (!pending.isEmpty()) {
            if (!enqueueNext(pending)) {
                deadLetters.addAll(pending);
            }
        }

        // All callouts are finished, so DML is safe from here on
        saveLogs(logs);

        /* if (!deadLetters.isEmpty()) {
            saveDeadLetters(deadLetters);
        } */
    }

    private static void saveLogs(List<CareMate_Webhook_Log__c> logs) {
        if (logs.isEmpty()) {
            return;
        }
        try {
            // allOrNone = false so one bad row never blocks the rest
            Database.insert(logs, false);
        } catch (Exception e) {
            System.debug(LoggingLevel.ERROR, 'Could not save CareMate webhook logs: ' + e.getMessage());
        }
    }

    private static String truncate(String value) {
        return value == null ? null : value.abbreviate(MAX_LOG_TEXT);
    }

    private static HttpResponse send(Delivery d, String secret) {
        // Fresh Unix timestamp (in seconds) and HMAC signature per attempt; d.body & d.eventId stay unchanged
        String ts = String.valueOf(Datetime.now().getTime() / 1000L);
        String signingInput = ts + '.' + d.body;
        Blob mac = Crypto.generateMac('hmacSHA256', Blob.valueOf(signingInput), Blob.valueOf(secret));
        String signature = 'v1=' + EncodingUtil.convertToHex(mac).toLowerCase();

        HttpRequest req = new HttpRequest();
        req.setEndpoint('callout:CareMate_Webhook');
        req.setMethod('POST');
        req.setHeader('Content-Type', 'application/json');
        req.setHeader('X-CareMate-Event-Id', d.eventId);
        req.setHeader('X-CareMate-Timestamp', ts);
        req.setHeader('X-CareMate-Signature', signature);
        req.setBody(d.body);
        req.setTimeout(CALLOUT_TIMEOUT_MS);
        return new Http().send(req);
    }

    // 1, 2, 4, 8, 10 minutes
    @TestVisible
    private static Integer backoffMinutes(Integer attempts) {
        Integer minutes = (Integer) Math.pow(2, attempts - 1);
        return Math.min(Math.max(minutes, 1), MAX_DELAY_MINUTES);
    }

    private static Boolean enqueueNext(List<Delivery> pending) {
        Datetime now = Datetime.now();
        Datetime earliest = null;
        Boolean anyDueNow = false;
        for (Delivery d : pending) {
            if (d.notBefore == null || d.notBefore <= now) {
                anyDueNow = true;
                break;
            }
            if (earliest == null || d.notBefore < earliest) {
                earliest = d.notBefore;
            }
        }

        Integer delay = 0;
        if (!anyDueNow && earliest != null) {
            Long secondsAway = Math.max(0L, (earliest.getTime() - now.getTime()) / 1000L);
            delay = (Integer) Math.ceil(secondsAway / 60.0);
            delay = Math.min(Math.max(delay, 1), MAX_DELAY_MINUTES);
        }

        if (Test.isRunningTest()) {
            lastChainedBatch = pending;
            return true;
        }
        if (Limits.getQueueableJobs() >= Limits.getLimitQueueableJobs()) {
            return false;
        }
        System.enqueueJob(new CareMateWebhookQueueable(pending), delay);
        return true;
    }

    // ------------------------------------------------------------------
    // Payload building (done once before the first attempt)
    // ------------------------------------------------------------------
    private static List<Delivery> buildDeliveries(List<CareMate_Referral_Event__e> events) {
        List<Delivery> result = new List<Delivery>();
        if (events == null || events.isEmpty()) {
            return result;
        }

        for (CareMate_Referral_Event__e evt : events) {
            Datetime occurredAt = evt.Occurred_At__c != null ? evt.Occurred_At__c : Datetime.now();
            Long epochSeconds = occurredAt.getTime() / 1000L;
            String eventId = (evt.Referral_Ref__c != null ? evt.Referral_Ref__c : '') + ':'
                + (evt.Scheduling_Status__c != null ? evt.Scheduling_Status__c : '') + ':'
                + String.valueOf(epochSeconds);

            Map<String, Object> payload = new Map<String, Object>{
                'event_id' => eventId,
                'escalation_reason' => evt.Escalation_Reason__c,
                'appointment_ref' => evt.Appointment_Ref__c,
                'window_end' => evt.Window_End__c,
                'patient_ref' => evt.Patient_Ref__c,
                'specialty_display' => evt.Specialty_Display__c,
                'preferred_practitioner_ref' => evt.Preferred_Practitioner_Ref__c,
                'priority' => evt.Priority__c,
                'window_start' => evt.Window_Start__c,
                'banner_seen_at' => evt.Banner_Seen_At__c,
                'occurred_at' => epochSeconds,
                'referral_ref' => evt.Referral_Ref__c,
                'specialty_code' => evt.Specialty_Code__c,
                'scheduling_status' => evt.Scheduling_Status__c,
                'escalated_at' => evt.Escalated_At__c,
                'snooze_until' => evt.Snooze_Until__c,
                'appointment_start' => evt.Appointment_Start__c,
                'reopen_reason' => evt.Reopen_Reason__c
            };

            // Serialize once; this exact string is used for both HMAC signing and request body
            String serializedBody = JSON.serialize(payload);
            result.add(new Delivery(eventId, serializedBody));
        }
        return result;
    }

    @TestVisible private static String testSecretOverride;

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