// Sends the spec's sample sequence to the deployed REST handler, one POST per event as Orders
// would, each signed with the secret stored in the Orders Settings custom setting.
// A sixth delivery has its body changed after signing, to show the signature check.
//
// Run:  sf apex run --file scripts/apex/simulate-order-events.apex | grep USER_DEBUG
// Expected end state (from the spec): ord_77d1e9 is sent, ord_52ab10 is cleared,
// evt_001 was processed once. Running it a second time shows every event as a duplicate;
// use scripts/apex/reset-demo.apex to start again.

List<String> events = new List<String>{
    '{ "subscriptionId": "sub_a1b2c3d4e5f67890abcdef12", "event": { "id": "evt_001", "type": "order.inProgress", "occurredAt": "2026-10-10T10:00:00Z", "version": "1.0" }, "data": { "orderId": "ord_77d1e9", "orderFriendlyId": "OR-261001-017-2231", "accountId": "acct_8f3c2a", "accountFriendlyId": "AC-260914-017-2231" } }',
    '{ "subscriptionId": "sub_a1b2c3d4e5f67890abcdef12", "event": { "id": "evt_002", "type": "order.waitingForParticipant", "occurredAt": "2026-10-11T10:00:00Z", "version": "1.0" }, "data": { "orderId": "ord_77d1e9", "orderFriendlyId": "OR-261001-017-2231", "accountId": "acct_8f3c2a", "accountFriendlyId": "AC-260914-017-2231" } }',
    '{ "subscriptionId": "sub_a1b2c3d4e5f67890abcdef12", "event": { "id": "evt_001", "type": "order.inProgress", "occurredAt": "2026-10-10T10:00:00Z", "version": "1.0" }, "data": { "orderId": "ord_77d1e9", "orderFriendlyId": "OR-261001-017-2231", "accountId": "acct_8f3c2a", "accountFriendlyId": "AC-260914-017-2231" } }',
    '{ "subscriptionId": "sub_a1b2c3d4e5f67890abcdef12", "event": { "id": "evt_004", "type": "order.sent", "occurredAt": "2026-10-12T14:03:11Z", "version": "1.0" }, "data": { "orderId": "ord_77d1e9", "orderFriendlyId": "OR-261001-017-2231", "accountId": "acct_8f3c2a", "accountFriendlyId": "AC-260914-017-2231" } }',
    '{ "subscriptionId": "sub_a1b2c3d4e5f67890abcdef12", "event": { "id": "evt_003", "type": "order.cleared", "occurredAt": "2026-10-09T09:41:27Z", "version": "1.0" }, "data": { "orderId": "ord_52ab10", "orderFriendlyId": "OR-260922-017-1187", "accountId": "acct_8f3c2a", "accountFriendlyId": "AC-260914-017-2231" } }'
};

// Sign each body the way Orders does: hex(HMAC-SHA256(body, shared secret)).
// Done here, not in production code, so that only the demo can create valid signatures.
String secret = Orders_Settings__c.getOrgDefaults().Signing_Secret__c;
if (String.isBlank(secret)) {
    throw new IllegalArgumentException('Set the signing secret first: Setup > Custom Settings > Orders Settings (see README).');
}
Map<String, String> signatureOf = new Map<String, String>();
for (String body : events) {
    signatureOf.put(body, EncodingUtil.convertToHex(Crypto.generateMac('hmacSHA256', Blob.valueOf(body), Blob.valueOf(secret))));
}

// Each delivery: label, body sent, signature sent.
List<List<String>> deliveries = new List<List<String>>();
for (Integer i = 0; i < events.size(); i++) {
    deliveries.add(new List<String>{ String.valueOf(i + 1), events[i], signatureOf.get(events[i]) });
}
String tampered = events[3].replace('order.sent', 'order.returned');
deliveries.add(new List<String>{ '6 (tampered)', tampered, signatureOf.get(events[3]) });

for (List<String> d : deliveries) {
    RestRequest req = new RestRequest();
    req.requestURI = '/services/apexrest/orders/events';
    req.httpMethod = 'POST';
    req.requestBody = Blob.valueOf(d[1]);
    req.addHeader('Content-Type', 'application/json');
    req.addHeader(OrdersSignatureVerifier.HEADER, d[2]);
    RestContext.request = req;
    RestContext.response = new RestResponse();

    OrdersEventResource.receive();

    Map<String, Object> evt = (Map<String, Object>) ((Map<String, Object>) JSON.deserializeUntyped(d[1])).get('event');
    System.debug(LoggingLevel.ERROR, 'Delivery ' + d[0] + ' ' + evt.get('id') + ' ' + evt.get('type') + ' -> HTTP ' +
        RestContext.response.statusCode + ' ' + RestContext.response.responseBody.toString());
}

// Compare the end state with the spec's expectation.
Map<String, String> statusByOrder = new Map<String, String>();
for (Order__c o : [SELECT External_Id__c, Status__c FROM Order__c WHERE External_Id__c IN ('ord_77d1e9', 'ord_52ab10')]) {
    statusByOrder.put(o.External_Id__c, o.Status__c);
}
Integer evt001Logs = [SELECT COUNT() FROM Order_Event__c WHERE Event_Id__c = 'evt_001'];
Boolean pass = statusByOrder.get('ord_77d1e9') == 'sent' && statusByOrder.get('ord_52ab10') == 'cleared' && evt001Logs == 1;

System.debug(LoggingLevel.ERROR, 'End state: ord_77d1e9=' + statusByOrder.get('ord_77d1e9') + ', ord_52ab10=' + statusByOrder.get('ord_52ab10') +
    ', evt_001 logged ' + evt001Logs + ' time(s) -> ' + (pass ? 'PASS' : 'FAIL (expected sent, cleared, 1)'));
