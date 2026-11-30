/**
 * Applies Orders status events (see the Orders API spec, "Events") to Account and Order__c,
 * and logs every event in Order_Event__c.
 *
 * Event body:
 *   { "subscriptionId": "...",
 *     "event": { "id": "evt_001", "type": "order.sent", "occurredAt": "2026-10-12T14:03:11Z", "version": "1.0" },
 *     "data":  { "orderId": "ord_77d1e9", "orderFriendlyId": "...", "accountId": "acct_8f3c2a", "accountFriendlyId": "..." } }
 * The new status is the event type without the "order." prefix.
 *
 * Delivery is at-least-once and out of order, so each event gets one of these outcomes:
 *   duplicate  event.id already logged (redelivery)                -> nothing changes, nothing logged
 *   stale      occurredAt is not newer than the order's last event -> logged, order unchanged
 *   ignored    signed correctly but unusable (bad JSON, unknown type, missing field) -> logged
 *   applied    order status updated                                -> logged
 *
 * Applied orders are then queued for OrderSyncJob, which fetches the details events don't carry.
 *
 * Runs without sharing: matching on external ids must see every Account and Order__c,
 * whatever record access the calling integration user has.
 */
public without sharing class OrderEventService {
    private static final String APPLIED = 'applied';
    private static final String DUPLICATE = 'duplicate';
    private static final String STALE = 'stale';
    private static final String IGNORED = 'ignored';
    private static final String TYPE_PREFIX = 'order.';

    public class OrderEvent {
        public String eventId;
        public String eventType;
        public Datetime occurredAt;
        public String status;
        public String orderId;
        public String orderFriendlyId;
        public String accountId;
        public String accountFriendlyId;
        /** The event JSON, stored in the log. */
        public String payload;
        /** Set when the event cannot be used; the event is then logged as ignored. */
        public String ignoreReason;
    }

    // ---------------------------------------------------------------------------------
    // Parsing
    // ---------------------------------------------------------------------------------

    /**
     * Parses a body holding one event or an array of events. Never throws: anything unusable
     * comes back as an event with ignoreReason set, so the caller can still answer 200. The
     * sender retries every non-2xx response and then suspends the subscription, so one bad
     * event must not cut off the feed.
     */
    public static List<OrderEvent> parse(String body) {
        Object root;
        try {
            root = JSON.deserializeUntyped(body);
        } catch (JSONException e) {
            OrderEvent invalid = new OrderEvent();
            invalid.payload = body;
            invalid.ignoreReason = 'Body is not valid JSON';
            return new List<OrderEvent>{ invalid };
        }

        List<Object> rawEvents = root instanceof List<Object> ? (List<Object>) root : new List<Object>{ root };
        Set<String> statuses = orderStatuses();

        List<OrderEvent> events = new List<OrderEvent>();
        for (Object raw : rawEvents) {
            events.add(toEvent(raw, statuses));
        }
        return events;
    }

    private static OrderEvent toEvent(Object raw, Set<String> statuses) {
        OrderEvent e = new OrderEvent();
        e.payload = JSON.serialize(raw);
        try {
            Map<String, Object> root = (Map<String, Object>) raw;
            Map<String, Object> evt = (Map<String, Object>) root.get('event');
            Map<String, Object> data = (Map<String, Object>) root.get('data');
            if (evt == null || data == null) {
                return ignore(e, 'Missing "event" or "data"');
            }
            e.eventId = (String) evt.get('id');
            e.eventType = (String) evt.get('type');
            e.occurredAt = JsonConverter.toDatetime(evt.get('occurredAt'));
            e.orderId = (String) data.get('orderId');
            e.orderFriendlyId = (String) data.get('orderFriendlyId');
            e.accountId = (String) data.get('accountId');
            e.accountFriendlyId = (String) data.get('accountFriendlyId');
        } catch (TypeException ex) {
            return ignore(e, 'Unexpected payload structure');
        }

        if (String.isBlank(e.eventId) || String.isBlank(e.orderId) || e.occurredAt == null) {
            return ignore(e, 'Missing event.id, event.occurredAt or data.orderId');
        }
        String status = e.eventType != null && e.eventType.startsWith(TYPE_PREFIX) ? e.eventType.removeStart(TYPE_PREFIX) : null;
        if (!statuses.contains(status)) {
            return ignore(e, 'Unsupported event type: ' + e.eventType);
        }
        e.status = status;
        return e;
    }

    private static OrderEvent ignore(OrderEvent e, String reason) {
        e.ignoreReason = reason;
        return e;
    }

    /** Active values of Order__c.Status__c: the statuses in the Orders API spec. */
    public static Set<String> orderStatuses() {
        Set<String> values = new Set<String>();
        for (Schema.PicklistEntry entry : Order__c.Status__c.getDescribe().getPicklistValues()) {
            if (entry.isActive()) {
                values.add(entry.getValue());
            }
        }
        return values;
    }

    // ---------------------------------------------------------------------------------
    // Processing
    // ---------------------------------------------------------------------------------

    /**
     * Applies a batch of events. Bulk-safe: a fixed number of queries and DML statements
     * whatever the batch size. All-or-nothing: a DML failure rolls everything back and is
     * rethrown, so the caller answers 503 and the sender's retry is processed normally.
     *
     * Returns the number of events per outcome (applied, duplicate, stale, ignored).
     */
    public static Map<String, Integer> process(List<OrderEvent> events) {
        // Number of events per outcome, returned to the sender as the response body.
        Map<String, Integer> counts = new Map<String, Integer>{ APPLIED => 0, DUPLICATE => 0, STALE => 0, IGNORED => 0 };

        // 1. The same event.id twice in one request: keep the first.
        Map<String, OrderEvent> byEventId = new Map<String, OrderEvent>();
        List<OrderEvent> candidates = new List<OrderEvent>();
        for (OrderEvent e : events) {
            if (e.eventId != null && byEventId.containsKey(e.eventId)) {
                increment(counts, DUPLICATE);
                continue;
            }
            if (e.eventId != null) {
                byEventId.put(e.eventId, e);
            }
            candidates.add(e);
        }

        // 2. Lock the existing orders first. A concurrent delivery for the same order waits
        //    here, and then sees the event log and lastEventAt this transaction wrote.
        Set<String> orderIds = new Set<String>();
        for (OrderEvent e : candidates) {
            if (e.ignoreReason == null) {
                orderIds.add(e.orderId);
            }
        }
        List<Order__c> lockedOrders = [
            SELECT External_Id__c, Last_Event_At__c
            FROM Order__c
            WHERE External_Id__c IN :orderIds
            FOR UPDATE
        ];
        Map<String, Datetime> lastEventAt = new Map<String, Datetime>();
        for (Order__c o : lockedOrders) {
            lastEventAt.put(o.External_Id__c, o.Last_Event_At__c);
        }

        // 3. Events already logged by an earlier request are redeliveries.
        Set<String> eventIds = byEventId.keySet();
        Set<String> alreadyLogged = new Set<String>();
        for (Order_Event__c logged : [SELECT Event_Id__c FROM Order_Event__c WHERE Event_Id__c IN :eventIds]) {
            alreadyLogged.add(logged.Event_Id__c);
        }

        // 4. Decide the outcome of each event. Per order, only the newest event is applied.
        List<Order_Event__c> logs = new List<Order_Event__c>();
        Map<String, OrderEvent> newestByOrder = new Map<String, OrderEvent>();
        for (OrderEvent e : candidates) {
            if (e.eventId != null && alreadyLogged.contains(e.eventId)) {
                increment(counts, DUPLICATE);
            } else if (e.ignoreReason != null) {
                logs.add(toLog(e, IGNORED, e.ignoreReason));
                increment(counts, IGNORED);
            } else if (lastEventAt.get(e.orderId) != null && e.occurredAt <= lastEventAt.get(e.orderId)) {
                logs.add(toLog(e, STALE, 'Not newer than the last applied event for this order'));
                increment(counts, STALE);
            } else {
                OrderEvent current = newestByOrder.get(e.orderId);
                OrderEvent older = e;
                if (current == null || e.occurredAt > current.occurredAt) {
                    newestByOrder.put(e.orderId, e);
                    older = current;
                }
                if (older != null) {
                    logs.add(toLog(older, STALE, 'A newer event for this order arrived in the same request'));
                    increment(counts, STALE);
                }
            }
        }
        for (OrderEvent e : newestByOrder.values()) {
            logs.add(toLog(e, APPLIED, null));
            increment(counts, APPLIED);
        }

        // 5. Write everything in one unit.
        Savepoint sp = Database.setSavepoint();
        try {
            if (!newestByOrder.isEmpty()) {
                createMissingAccounts(newestByOrder.values());
                upsertOrders(newestByOrder.values(), lastEventAt.keySet());
            }
            insert logs;
        } catch (Exception ex) {
            Database.rollback(sp);
            throw ex;
        }

        // 6. Events carry only the status: fetch amount, lines and account name asynchronously.
        OrderSyncJob.enqueue(newestByOrder.keySet());
        return counts;
    }

    private static void increment(Map<String, Integer> counts, String outcome) {
        counts.put(outcome, counts.get(outcome) + 1);
    }

    /**
     * Creates a stub Account for any accountId not yet in Salesforce, named after its friendly
     * id until the account details are fetched from the Orders API. Existing accounts are not touched.
     */
    private static void createMissingAccounts(List<OrderEvent> events) {
        Map<String, OrderEvent> missing = new Map<String, OrderEvent>();
        for (OrderEvent e : events) {
            if (String.isNotBlank(e.accountId)) {
                missing.put(e.accountId, e);
            }
        }
        if (missing.isEmpty()) {
            return;
        }
        Set<String> accountIds = missing.keySet();
        for (Account a : [SELECT External_Id__c FROM Account WHERE External_Id__c IN :accountIds]) {
            missing.remove(a.External_Id__c);
        }
        List<Account> stubs = new List<Account>();
        for (OrderEvent e : missing.values()) {
            stubs.add(
                new Account(
                    Name = (String.isNotBlank(e.accountFriendlyId) ? e.accountFriendlyId : e.accountId).left(255),
                    External_Id__c = e.accountId,
                    Friendly_Id__c = e.accountFriendlyId
                )
            );
        }
        insert stubs;
    }

    /** Upserts the status and identifiers carried by the event. Other order fields are left as they are. */
    private static void upsertOrders(List<OrderEvent> events, Set<String> existingOrderIds) {
        List<Order__c> orders = new List<Order__c>();
        for (OrderEvent e : events) {
            Order__c o = new Order__c(External_Id__c = e.orderId, Status__c = e.status, Last_Event_At__c = e.occurredAt);
            if (String.isNotBlank(e.orderFriendlyId)) {
                o.Name = e.orderFriendlyId.left(80);
                o.Friendly_Id__c = e.orderFriendlyId;
            } else if (!existingOrderIds.contains(e.orderId)) {
                o.Name = e.orderId.left(80);
            }
            if (String.isNotBlank(e.accountId)) {
                o.Account__r = new Account(External_Id__c = e.accountId);
            }
            orders.add(o);
        }
        upsert orders Order__c.External_Id__c;
    }

    private static Order_Event__c toLog(OrderEvent e, String outcome, String message) {
        Order_Event__c log = new Order_Event__c(
            Name = (e.eventId != null ? e.eventId : 'unidentified event').left(80),
            Event_Id__c = e.eventId,
            Type__c = e.eventType?.left(255),
            Occurred_At__c = e.occurredAt,
            Order_External_Id__c = e.orderId?.left(255),
            Outcome__c = outcome,
            Message__c = message?.left(255),
            Payload__c = e.payload?.left(32768)
        );
        // Applied and stale events always have an order (stored, or upserted in this request).
        if (outcome != IGNORED) {
            log.Order__r = new Order__c(External_Id__c = e.orderId);
        }
        return log;
    }
}
