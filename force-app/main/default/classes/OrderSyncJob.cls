/**
 * Fills in what events don't carry, from the Orders API:
 *   GET /orders/{id}    amount, participant, dates and lines
 *   GET /accounts/{id}  account name and friendlyId (only for accounts never synced)
 *
 * Queued by OrderEventService after events are applied, so the event endpoint answers quickly
 * and never waits on Orders. If the API is down, the order still shows its status from the
 * event; the details are filled in by the next event's sync.
 *
 * Status is owned by events. The API's status is used only when its updatedAt is newer than the
 * order's lastEventAt; the snapshot then counts as the latest event, so an older event that
 * arrives later is treated as stale.
 *
 * Limits: at most MAX_ORDERS_PER_JOB orders per run (2 callouts each at most), well under the
 * 100-callout limit. The rest goes to a chained job. On HTTP 429 the remaining orders are
 * rescheduled after Retry-After.
 */
public without sharing class OrderSyncJob implements Queueable, Database.AllowsCallouts {
    @TestVisible
    private static final Integer MAX_ORDERS_PER_JOB = 20;
    private static final Integer MAX_DELAY_MINUTES = 10;

    private final List<String> orderIds;

    public OrderSyncJob(Set<String> orderIds) {
        this.orderIds = new List<String>(orderIds);
    }

    /** Queues a sync for these orders, if the transaction can still queue a job. */
    public static void enqueue(Set<String> orderIds) {
        if (orderIds.isEmpty() || Limits.getQueueableJobs() >= Limits.getLimitQueueableJobs()) {
            return;
        }
        System.enqueueJob(new OrderSyncJob(orderIds));
    }

    public void execute(QueueableContext context) {
        OrdersApiClient api = new OrdersApiClient();

        // 1. All callouts first: a callout is not allowed after DML in the same transaction.
        Map<String, OrdersApiClient.ApiOrder> fetchedOrders = new Map<String, OrdersApiClient.ApiOrder>();
        Integer retryAfterSeconds;
        Integer next = 0;
        while (next < orderIds.size() && next < MAX_ORDERS_PER_JOB) {
            String orderId = orderIds[next];
            try {
                OrdersApiClient.ApiOrder o = api.getOrder(orderId);
                if (o != null) {
                    fetchedOrders.put(orderId, o);
                } else {
                    log('Order not found in Orders: ' + orderId);
                }
            } catch (OrdersApiClient.RateLimitedException e) {
                retryAfterSeconds = e.retryAfterSeconds;
                break; // this order and the rest are rescheduled below
            } catch (Exception e) {
                log('Could not fetch order ' + orderId + ': ' + e.getMessage());
            }
            next++;
        }

        Map<String, OrdersApiClient.ApiAccount> fetchedAccounts = new Map<String, OrdersApiClient.ApiAccount>();
        if (retryAfterSeconds == null) {
            fetchedAccounts = fetchUnsyncedAccounts(api, fetchedOrders.values());
        }

        // 2. Save.
        saveOrders(fetchedOrders);
        saveAccounts(fetchedAccounts);

        // 3. Whatever was not reached goes to the next job.
        List<String> remaining = new List<String>();
        for (Integer i = next; i < orderIds.size(); i++) {
            remaining.add(orderIds[i]);
        }
        if (!remaining.isEmpty()) {
            OrderSyncJob nextJob = new OrderSyncJob(new Set<String>(remaining));
            if (retryAfterSeconds != null) {
                Integer delayMinutes = Math.min(MAX_DELAY_MINUTES, Math.max(1, (Integer) Math.ceil(retryAfterSeconds / 60.0)));
                System.enqueueJob(nextJob, delayMinutes);
            } else {
                System.enqueueJob(nextJob);
            }
        }
    }

    /** Fetches only accounts that were never synced (Updated_At__c empty): there are no account events, and names rarely change. */
    private static Map<String, OrdersApiClient.ApiAccount> fetchUnsyncedAccounts(OrdersApiClient api, List<OrdersApiClient.ApiOrder> orders) {
        Set<String> accountIds = new Set<String>();
        for (OrdersApiClient.ApiOrder o : orders) {
            if (String.isNotBlank(o.accountId)) {
                accountIds.add(o.accountId);
            }
        }
        Map<String, OrdersApiClient.ApiAccount> fetched = new Map<String, OrdersApiClient.ApiAccount>();
        for (Account a : [SELECT External_Id__c FROM Account WHERE External_Id__c IN :accountIds AND Updated_At__c = NULL]) {
            try {
                OrdersApiClient.ApiAccount apiAccount = api.getAccount(a.External_Id__c);
                if (apiAccount != null) {
                    fetched.put(a.External_Id__c, apiAccount);
                }
            } catch (OrdersApiClient.RateLimitedException e) {
                break; // still unsynced, so the next job picks it up
            } catch (Exception e) {
                log('Could not fetch account ' + a.External_Id__c + ': ' + e.getMessage());
            }
        }
        return fetched;
    }

    private static void saveOrders(Map<String, OrdersApiClient.ApiOrder> fetched) {
        if (fetched.isEmpty()) {
            return;
        }
        Set<String> statuses = OrderEventService.orderStatuses();
        Set<String> orderIds = fetched.keySet();
        // Lock, so an event processed at the same moment can't interleave with this update.
        List<Order__c> orders = [SELECT Id, External_Id__c, Last_Event_At__c FROM Order__c WHERE External_Id__c IN :orderIds FOR UPDATE];

        List<Order_Line__c> lines = new List<Order_Line__c>();
        Set<String> keptLineKeys = new Set<String>();
        for (Order__c o : orders) {
            OrdersApiClient.ApiOrder api = fetched.get(o.External_Id__c);
            o.Participant_Ref__c = api.participantRef;
            o.Amount__c = api.amount;
            o.Created_At__c = api.createdAt;
            o.Updated_At__c = api.updatedAt;
            Boolean snapshotIsNewer = api.updatedAt != null && (o.Last_Event_At__c == null || api.updatedAt > o.Last_Event_At__c);
            if (snapshotIsNewer && statuses.contains(api.status)) {
                o.Status__c = api.status;
                o.Last_Event_At__c = api.updatedAt;
            }

            // Line ids (ol_1) are only unique within an order, so the key includes the order id.
            for (OrdersApiClient.ApiLine l : api.lines) {
                if (String.isBlank(l.id)) {
                    continue;
                }
                String key = o.External_Id__c + ':' + l.id;
                keptLineKeys.add(key);
                lines.add(
                    new Order_Line__c(
                        External_Id__c = key,
                        Name = l.id.left(80),
                        Order__c = o.Id,
                        Type__c = l.lineType,
                        Status__c = statuses.contains(l.status) ? l.status : null,
                        Amount__c = l.amount
                    )
                );
            }
        }

        update orders;
        // The API returns every line of the order, so lines no longer in it are removed.
        delete [SELECT Id FROM Order_Line__c WHERE Order__c IN :orders AND External_Id__c NOT IN :keptLineKeys];
        upsert lines Order_Line__c.External_Id__c;
    }

    private static void saveAccounts(Map<String, OrdersApiClient.ApiAccount> fetched) {
        List<Account> accounts = new List<Account>();
        for (String accountId : fetched.keySet()) {
            OrdersApiClient.ApiAccount a = fetched.get(accountId);
            Account acc = new Account(External_Id__c = accountId, Friendly_Id__c = a.friendlyId, Updated_At__c = a.updatedAt);
            if (String.isNotBlank(a.name)) {
                acc.Name = a.name.left(255);
            }
            accounts.add(acc);
        }
        upsert accounts Account.External_Id__c;
    }

    private static void log(String message) {
        System.debug(LoggingLevel.ERROR, 'OrderSyncJob: ' + message);
    }
}
