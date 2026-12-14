trigger CareMateReferralEventTrigger on CareMate_Referral_Event__e (after insert) {
    if (Trigger.isAfter && Trigger.isInsert && !Trigger.new.isEmpty()) {
    System.debug('Vidya inside trigger');
        System.enqueueJob(new CareMateWebhookQueueable(Trigger.new));
    }
}