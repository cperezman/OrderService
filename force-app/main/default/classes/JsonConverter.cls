/**
 * Converts already-parsed JSON values from Orders (events and API responses) into Apex types.
 * Invalid values come back as null instead of throwing, so callers decide what is required.
 */
public with sharing class JsonConverter {
    /** ISO-8601 timestamp such as 2026-10-12T14:03:11Z. */
    public static Datetime toDatetime(Object obj) {
        if (obj == null) {
            return null;
        }
        try {
            return (Datetime) JSON.deserialize('"' + String.valueOf(obj) + '"', Datetime.class);
        } catch (Exception e) {
            return null;
        }
    }

    /** Money object { "value": "1250.00", "currency": "USD" }; the org is single-currency, so only the value is kept. */
    public static Decimal toAmount(Object obj) {
        Object value = obj instanceof Map<String, Object> ? ((Map<String, Object>) obj).get('value') : obj;
        if (value == null) {
            return null;
        }
        try {
            return Decimal.valueOf(String.valueOf(value));
        } catch (TypeException e) {
            return null;
        }
    }
}
