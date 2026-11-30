/**
 * Verifies the signature of inbound Orders events.
 * Per the Orders API spec: Orders-Signature = hex(HMAC-SHA256(raw request body, shared secret)).
 */
public with sharing class OrdersSignatureVerifier {
    public static final String HEADER = 'Orders-Signature';
    private static final String ALGORITHM = 'hmacSHA256';

    /** True if the signature matches the raw body. Fails closed: no secret or no signature means invalid. */
    public static Boolean isValid(Blob rawBody, String signature) {
        String secret = getSecret();
        if (rawBody == null || String.isBlank(signature) || String.isBlank(secret)) {
            return false;
        }
        try {
            //checks the authenticity and integrity of the cipher text
            return Crypto.verifyHMac(ALGORITHM, rawBody, Blob.valueOf(secret), EncodingUtil.convertFromHex(signature.trim()));
        } catch (InvalidParameterValueException e) {
            System.debug(LoggingLevel.ERROR, 'OrdersSignatureVerifier.isValid: ' + e.getMessage() + ' (rawBody length: ' + rawBody.size() + ', signature: ' + signature + ')');
            return false; // the signature is not valid hex
        }
    }

    /** Org default of a protected hierarchy custom setting: cached, so reading it uses no SOQL. */
    private static String getSecret() {
        return Orders_Settings__c.getOrgDefaults().Signing_Secret__c;
    }
}
