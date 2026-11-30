/**
 * Inbound endpoint for Orders status events: POST /services/apexrest/orders/events
 *
 * The sender retries any non-2xx response (or no answer within 10 s) three times, then
 * suspends the subscription. So:
 *   401  signature missing or invalid: the only rejection, as the requirements ask
 *   200  every correctly signed event, including duplicate, stale and ignored ones
 *        (unusable events are logged in Order_Event__c instead of being rejected)
 *   503  unexpected failure such as a lock timeout: a retry is safe and wanted
 */
@RestResource(urlMapping='/orders/events')
global with sharing class OrdersEventResource {
    @HttpPost
    global static void receive() {
        RestRequest req = RestContext.request;
        RestResponse res = RestContext.response;

        if (!OrdersSignatureVerifier.isValid(req.requestBody, header(req, OrdersSignatureVerifier.HEADER))) {
            respond(res, 401, new Map<String, Object>{ 'error' => 'invalid_signature' });
            return;
        }

        try {
            List<OrderEventService.OrderEvent> events = OrderEventService.parse(req.requestBody.toString());
            // e.g. {"applied":1,"duplicate":0,"stale":0,"ignored":0}
            respond(res, 200, OrderEventService.process(events));
        } catch (Exception e) {
            System.debug(LoggingLevel.ERROR, 'Orders event processing failed: ' + e.getMessage() + '\n' + e.getStackTraceString());
            respond(res, 503, new Map<String, Object>{ 'error' => 'processing_failed' });
        }
    }

    /** Header names are case-insensitive in HTTP, so look the header up that way. */
    private static String header(RestRequest req, String name) {
        for (String key : req.headers.keySet()) {
            if (key.equalsIgnoreCase(name)) {
                return req.headers.get(key);
            }
        }
        return null;
    }

    private static void respond(RestResponse res, Integer status, Object body) {
        res.statusCode = status;
        res.addHeader('Content-Type', 'application/json');
        res.responseBody = Blob.valueOf(JSON.serialize(body));
    }
}
