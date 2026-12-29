package com.pace.pace

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.security.KeyPairGenerator
import java.security.Signature
import java.security.interfaces.RSAPublicKey
import java.util.Base64

class SubscriptionIdentityTest {
    private val pair = KeyPairGenerator.getInstance("RSA").apply { initialize(2048) }.generateKeyPair()
    private val publicKey = pair.public as RSAPublicKey
    private fun encode(bytes: ByteArray) = Base64.getUrlEncoder().withoutPadding().encodeToString(bytes)
    private val keys = JSONArray().put(JSONObject().put("kid", "test").put("kty", "RSA")
        .put("n", encode(publicKey.modulus.toByteArray())).put("e", encode(publicKey.publicExponent.toByteArray())))
    private fun claims() = JSONObject().put("iss", "https://auth.openai.com").put("aud", "client")
        .put("sub", "user").put("nonce", "nonce").put("iat", 900).put("exp", 1100)
    private fun token(claims: JSONObject, alg: String = "RS256"): String {
        val payload = encode(JSONObject().put("alg", alg).put("kid", "test").toString().toByteArray()) + "." + encode(claims.toString().toByteArray())
        val sig = Signature.getInstance("SHA256withRSA").apply { initSign(pair.private); update(payload.toByteArray()) }.sign()
        return "$payload.${encode(sig)}"
    }
    private fun verify(jwt: String) = SubscriptionIdentity.verify(jwt, "client", "nonce", keys, 1000) { Base64.getUrlDecoder().decode(it) }
    @Test fun validSignatureAndClaimsPass() { assertEquals("user", verify(token(claims())).getString("sub")) }
    @Test fun rejectsWrongIssuerAudienceNonceAndExpiry() {
        for ((key, value) in listOf("iss" to "https://example.com", "aud" to "other", "nonce" to "other", "sub" to "", "exp" to 999, "iat" to 1200, "nbf" to 1200)) {
            assertThrows(Exception::class.java) { verify(token(claims().put(key, value))) }
        }
    }
    @Test fun rejectsTamperedSignatureAndAlgorithm() {
        val parts = token(claims()).split('.')
        assertThrows(Exception::class.java) { verify(parts[0] + "." + encode(claims().put("sub", "attacker").toString().toByteArray()) + "." + parts[2]) }
        assertThrows(Exception::class.java) { verify(token(claims(), "none")) }
    }
    @Test fun multipleAudiencesRequireAuthorizedParty() {
        val claims = claims().put("aud", JSONArray().put("client").put("another"))
        assertThrows(Exception::class.java) { verify(token(claims)) }
        assertEquals("user", verify(token(claims.put("azp", "client"))).getString("sub"))
    }
}
