/**
 * Read-only client for the Orders API v1. The Orders_API Named Credential supplies the base
 * URL and the Bearer token, so neither appears in code.
 *
 * Translates the API's JSON into small typed classes, so the rest of the code never deals with
 * the wire format.
 *   200  parsed result
 *   404  null (unknown id)
 *   429  RateLimitedException carrying Retry-After, so the caller can reschedule
 *   other ApiException; network failures surface as CalloutException
 */
public with sharing class OrdersApiClient {
    private static final String BASE_URL = 'callout:Orders_API';
    private static final Integer TIMEOUT_MS = 10000;
    private static final Integer DEFAULT_RETRY_AFTER_SECONDS = 60;

    public virtual class ApiException extends Exception {
    }

    public class RateLimitedException extends ApiException {
        public Integer retryAfterSeconds;
    }

    public class ApiAccount {
        public String id;
        public String friendlyId;
        public String name;
        public Datetime updatedAt;
    }

    public class ApiOrder {
        public String id;
        public String friendlyId;
        public String accountId;
        public String participantRef;
        public String status;
        public Decimal amount;
        public Datetime createdAt;
        public Datetime updatedAt;
        public List<ApiLine> lines = new List<ApiLine>();
    }

    public class ApiLine {
        public String id;
        public String lineType;
        public String status;
        public Decimal amount;
    }

    /** GET /accounts/{accountId}. Returns null if the account is unknown. */
    public ApiAccount getAccount(String accountId) {
        Map<String, Object> body = get('/accounts/' + EncodingUtil.urlEncode(accountId, 'UTF-8'));
        if (body == null) {
            return null;
        }
        ApiAccount a = new ApiAccount();
        a.id = (String) body.get('id');
        a.friendlyId = (String) body.get('friendlyId');
        a.name = (String) body.get('name');
        a.updatedAt = JsonConverter.toDatetime(body.get('updatedAt'));
        return a;
    }

    /** GET /orders/{orderId}, including its lines. Returns null if the order is unknown. */
    public ApiOrder getOrder(String orderId) {
        Map<String, Object> body = get('/orders/' + EncodingUtil.urlEncode(orderId, 'UTF-8'));
        if (body == null) {
            return null;
        }
        ApiOrder o = new ApiOrder();
        o.id = (String) body.get('id');
        o.friendlyId = (String) body.get('friendlyId');
        o.accountId = (String) body.get('accountId');
        o.participantRef = (String) body.get('participantRef');
        o.status = (String) body.get('status');
        o.amount = JsonConverter.toAmount(body.get('amount'));
        o.createdAt = JsonConverter.toDatetime(body.get('createdAt'));
        o.updatedAt = JsonConverter.toDatetime(body.get('updatedAt'));
        if (body.get('lines') instanceof List<Object>) {
            for (Object rawLine : (List<Object>) body.get('lines')) {
                Map<String, Object> l = (Map<String, Object>) rawLine;
                ApiLine line = new ApiLine();
                line.id = (String) l.get('id');
                line.lineType = (String) l.get('type');
                line.status = (String) l.get('status');
                line.amount = JsonConverter.toAmount(l.get('amount'));
                o.lines.add(line);
            }
        }
        return o;
    }

    private Map<String, Object> get(String path) {
        HttpRequest req = new HttpRequest();
        req.setEndpoint(BASE_URL + path);
        req.setMethod('GET');
        req.setHeader('Accept', 'application/json');
        req.setTimeout(TIMEOUT_MS);

        HttpResponse res = new Http().send(req);
        Integer status = res.getStatusCode();
        if (status == 200) {
            try {
                return (Map<String, Object>) JSON.deserializeUntyped(res.getBody());
            } catch (Exception e) {
                throw new ApiException('Orders API returned an unreadable body for GET ' + path);
            }
        }
        if (status == 404) {
            return null;
        }
        if (status == 429) {
            RateLimitedException e = new RateLimitedException('Orders API rate limit reached');
            e.retryAfterSeconds = parseSeconds(res.getHeader('Retry-After'));
            throw e;
        }
        throw new ApiException('Orders API returned HTTP ' + status + ' for GET ' + path);
    }

    private static Integer parseSeconds(String header) {
        try {
            return Integer.valueOf(header.trim());
        } catch (Exception e) {
            return DEFAULT_RETRY_AFTER_SECONDS;
        }
    }
}
