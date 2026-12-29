package com.pace.pace

import android.content.SharedPreferences
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.*
import org.junit.Test
import java.lang.reflect.Proxy
import java.net.Socket
import java.net.URI
import java.net.URLDecoder
import java.security.KeyPairGenerator
import java.security.MessageDigest
import java.security.Signature
import java.security.interfaces.RSAPublicKey
import java.util.Base64
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import javax.crypto.KeyGenerator

class SubscriptionLoginTest {
    private class MemoryStore : SubscriptionStore {
        var record: JSONObject? = null
        var writes = 0
        override fun read() = record
        override fun write(value: JSONObject) { record = value; writes++ }
        override fun clear() { record = null }
    }

    private val store = MemoryStore()
    private val browser = mutableListOf<Map<String, String>>()
    private val exchanges = mutableListOf<Map<String, String>>()
    private var scope = "openid chatgpt.tokens.use.direct"
    private var subject = "synthetic-user"
    private var wrongNonce = false
    private var beforeExchange: () -> Unit = {}
    @Volatile private var now = 0L
    private var starts = 0
    private var stops = 0
    private var removed = 0
    private var beforeStart: (LoginSession) -> Unit = { session ->
        starts++
        check(session.started { stops++ })
    }
    private lateinit var foregroundSession: LoginSession
    private val login = subscription()

    private fun subscription() = ChatGptSubscription(store, "synthetic-host", { url ->
        browser += URI(url).rawQuery.split('&').associate {
            it.substringBefore('=') to URLDecoder.decode(it.substringAfter('='), "UTF-8")
        }
    }, { url, form ->
        when (url) {
            ChatGptSubscription.TOKEN -> {
                exchanges += checkNotNull(form)
                val nonce = browser.last().getValue("nonce")
                beforeExchange()
                JSONObject().put("access_token", "synthetic-token").put("expires_in", 3600)
                    .put("scope", scope).put("id_token", token(if (wrongNonce) "wrong" else nonce, subject))
            }
            "https://auth.openai.com/.well-known/jwks.json" -> JSONObject().put("keys", keys)
            else -> error("No remote traffic")
        }
    }, elapsed = { now }, foreground = { interrupted ->
        lateinit var session: LoginSession
        session = LoginSession({ beforeStart(session) }, { removed++ }, interrupted)
        foregroundSession = session
        session
    })

    @After fun close() {
        login.cancel()
        assertEquals("Unreleased foreground sessions", starts, stops)
    }

    private fun callback(query: String = "code=synthetic&client_id=issued", state: String = browser.last().getValue("state")): String {
        val uri = URI(browser.last().getValue("redirect_uri"))
        return Socket(uri.host, uri.port).use {
            it.soTimeout = 3000
            it.getOutputStream().write("GET ${uri.path}?state=$state&$query HTTP/1.1\r\nHost: ${uri.authority}\r\n\r\n".toByteArray())
            it.getInputStream().bufferedReader().readText()
        }
    }

    private fun finished(): Pair<String, String> {
        repeat(300) {
            val status = login.snapshot()
            if (status.first != "pending") return status
            Thread.sleep(10)
        }
        error("Login did not finish")
    }

    @Test fun successfulRegistrationUsesExactRedirectAndS256OnlyOnce() {
        login.startLogin()
        login.startLogin()
        val request = browser.single()
        assertEquals("dynamic_agent_client", request["client_id"])
        assertEquals("S256", request["code_challenge_method"])
        assertFalse(request.containsKey("code_verifier"))
        assertTrue(request.getValue("redirect_uri").matches(Regex("http://127[.]0[.]0[.]1:[0-9]+/auth/callback")))
        assertTrue(callback().startsWith("HTTP/1.1 200"))
        assertEquals("ready", finished().first)
        val grant = exchanges.single()
        val verifier = grant.getValue("code_verifier")
        assertTrue(verifier.matches(Regex("[A-Za-z0-9_-]{43,128}")))
        assertEquals(request["code_challenge"], encode(MessageDigest.getInstance("SHA-256").digest(verifier.toByteArray())))
        assertEquals(request["redirect_uri"], grant["redirect_uri"])
        assertEquals("issued", grant["client_id"])
        assertEquals("synthetic", grant["code"])
        assertEquals("synthetic-token", subscription().accessToken())
        assertThrows(java.io.IOException::class.java) { callback() }
        assertEquals(1, store.writes)
    }

    @Test fun wrongNonceOrUntrustedClientCannotSaveOrExposeCredentials() {
        for (query in listOf("code=synthetic", "code=synthetic&client_id=dynamic_agent_client", "error=access_denied")) {
            login.startLogin()
            callback(query)
            assertEquals("error", finished().first)
        }
        assertTrue(exchanges.isEmpty())
        wrongNonce = true
        login.startLogin()
        callback()
        assertEquals("error", finished().first)
        assertFalse(login.snapshot().second.contains("synthetic"))
        assertNull(store.record)
    }

    @Test fun verifiedIdentityWithoutPlanCannotInvokeAndReauthorizationIsAccountBound() {
        scope = "openid"
        login.startLogin()
        callback()
        assertEquals("limited", finished().first)
        assertThrows(IllegalStateException::class.java) { login.accessToken() }
        scope = "openid chatgpt.tokens.use.direct"
        login.startLogin()
        assertEquals("issued", browser.last()["client_id"])
        assertFalse("agent_name_hint" in browser.last())
        callback("code=synthetic&client_id=other")
        assertEquals("limited", finished().first)
        assertEquals(1, exchanges.size)
        subject = "other"
        login.startLogin()
        callback("code=synthetic")
        assertEquals("limited", finished().first)
        assertEquals(1, store.writes)
        subject = "synthetic-user"
        login.startLogin()
        callback("code=synthetic")
        assertEquals("ready", finished().first)
        assertEquals("issued", exchanges.last()["client_id"])
    }

    @Test fun staleStateCannotConsumeRetryAndFailedReauthorizationPreservesAccount() {
        login.startLogin()
        val first = browser.single()
        login.cancel()
        assertEquals("login", login.snapshot().first)
        login.startLogin()
        for (key in listOf("code_challenge", "nonce", "state")) assertNotEquals(first[key], browser.last()[key])
        assertTrue(callback(state = first.getValue("state")).startsWith("HTTP/1.1 400"))
        assertEquals("pending", login.snapshot().first)
        callback()
        assertEquals("ready", finished().first)
        login.startLogin()
        callback("error=access_denied")
        assertEquals("ready", finished().first)
        assertEquals(1, store.writes)
        assertEquals("synthetic-token", login.accessToken())
    }

    private fun duringExchange(action: () -> Unit) {
        val entered = CountDownLatch(1)
        val release = CountDownLatch(1)
        lateinit var worker: Thread
        beforeExchange = {
            worker = Thread.currentThread()
            entered.countDown()
            check(release.await(4, TimeUnit.SECONDS))
        }
        login.startLogin()
        callback()
        assertTrue(entered.await(3, TimeUnit.SECONDS))
        try { action() } finally { release.countDown() }
        worker.join(3000)
        assertFalse(worker.isAlive)
        assertEquals(0, store.writes)
    }

    @Test fun cancelledExchangeCannotFinishOverRetry() {
        duringExchange { login.cancel(); login.startLogin() }
        assertEquals("pending", login.snapshot().first)
        callback()
        assertEquals("ready", finished().first)
        assertEquals(1, store.writes)
    }

    @Test fun logoutInvalidatesInFlightExchange() {
        duringExchange { assertTrue(login.logout()) }
        assertEquals("login", login.snapshot().first)
        assertNull(store.record)
    }

    @Test fun assistantCancelIsRoutedWithoutChangingProviderOrStoredSession() {
        val prefs = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences::class.java)) { _, method, args ->
            check(method.name == "getString")
            if (args[0] == "provider") "custom" else args[1]
        } as SharedPreferences
        val assistant = LocalAssistant(prefs, login)
        fun request(op: String) = assistant.request(op, emptyMap())
        request("provider_login")
        callback()
        assertEquals("ready", finished().first)
        request("provider_login")
        assertEquals("pending", request("provider_get")["chatgpt"])
        assertEquals("已取消登录。", request("provider_cancel")["message"])
        val status = request("provider_get")
        assertEquals("已取消登录。", status["chatgptNotice"])
        assertEquals("custom", status["provider"])
        assertEquals("ready", status["chatgpt"])
        assertEquals(1, store.writes)
    }

    @Test fun timeoutBeforeOrDuringExchangeDiscardsLateResults() {
        login.startLogin()
        now += 180_000
        assertEquals("error", login.snapshot().first)
        assertThrows(java.io.IOException::class.java) { callback() }
        duringExchange { now += 180_000 }
        assertTrue(finished().second.contains("超时"))
        assertNull(store.record)
    }

    @Test fun browserOrTransportFailureIsRedactedAndRetryable() {
        val unavailable = ChatGptSubscription(store, "host", { error("synthetic-secret") }, elapsed = { now })
        assertFalse(unavailable.startLogin().contains("synthetic"))
        assertEquals("error", unavailable.snapshot().first)
        beforeExchange = { error("synthetic-secret") }
        login.startLogin()
        callback()
        assertEquals("error", finished().first)
        assertFalse(login.snapshot().second.contains("synthetic"))
        beforeExchange = {}
        login.startLogin()
        callback()
        assertEquals("ready", finished().first)
    }

    @Test fun browserWaitsForForegroundAndCancelDuringLaunchReleasesWaiter() {
        val entered = CountDownLatch(1)
        beforeStart = { entered.countDown() }
        val worker = Thread { login.startLogin() }.apply { start() }
        assertTrue(entered.await(2, TimeUnit.SECONDS))
        assertTrue(browser.isEmpty())
        assertEquals("pending", login.snapshot().first)
        login.cancel()
        worker.join(2000)
        assertFalse(worker.isAlive)
        assertFalse(foregroundSession.started { fail() })
        assertEquals(1, removed)
        assertTrue(browser.isEmpty())
        assertEquals("login", login.snapshot().first)
    }

    @Test fun blockedServiceCannotOpenBrowserOrLeakErrors() {
        beforeStart = { throw SecurityException("synthetic-secret") }
        assertFalse(login.startLogin().contains("synthetic"))
        assertTrue(login.snapshot().second.contains("等待服务"))
        assertEquals(1, removed)
        assertTrue(browser.isEmpty())
        assertNull(store.record)
    }

    @Test fun systemStopInvalidatesThisAttemptOnly() {
        login.startLogin()
        login.startLogin()
        val first = foregroundSession
        assertEquals(1, starts)
        assertTrue(callback(state = "wrong").startsWith("HTTP/1.1 400"))
        assertEquals(0, stops)
        first.lost()
        assertEquals("error", login.snapshot().first)
        assertEquals(1, stops)
        assertThrows(java.io.IOException::class.java) { callback() }
        login.startLogin()
        first.lost()
        assertEquals("pending", login.snapshot().first)
        callback()
        assertEquals("ready", finished().first)
        assertEquals(2, stops)
        assertEquals(2, removed)
        assertEquals(1, store.writes)
    }

    @Test fun elapsedDeadlineDuringStartupPreventsBrowserLaunch() {
        beforeStart = { session ->
            now += 180_000
            starts++
            check(session.started { stops++ })
        }
        assertTrue(login.startLogin().contains("超时"))
        assertTrue(browser.isEmpty())
        assertEquals(1, stops)
    }

    @Test fun foregroundStartTimeoutIgnoresLateArrival() {
        val session = LoginSession({}, { removed++ }, { fail() })
        assertFalse(session.awaitStart(5))
        assertFalse(session.started { fail() })
        session.lost()
        assertEquals(1, removed)
    }

    @Test fun serviceLossDuringExchangeCannotCommitOldResult() {
        duringExchange {
            foregroundSession.lost()
            login.startLogin()
        }
        assertEquals("pending", login.snapshot().first)
        assertEquals(1, stops)
        assertEquals(0, store.writes)
    }

    @Test fun browserFailureReleasesTheForegroundSession() {
        val blocked = ChatGptSubscription(store, "host", { error("synthetic-secret") },
            elapsed = { now }, foreground = { interrupted ->
                LoginSession({ beforeStart(foregroundSession) }, { removed++ }, interrupted)
                    .also { foregroundSession = it }
            })
        assertTrue(blocked.startLogin().contains("浏览器"))
        assertEquals(1, removed)
        assertEquals(1, stops)
        assertFalse(blocked.snapshot().second.contains("synthetic"))
    }

    @Test fun storedBytesUseFreshIvAndRejectModification() {
        val key = KeyGenerator.getInstance("AES").generateKey()
        val record = JSONObject().put("access_token", "synthetic-token")
        val bytes = SubscriptionCipher.encrypt(record, key)
        assertFalse(String(bytes).contains("synthetic-token"))
        assertFalse(bytes.contentEquals(SubscriptionCipher.encrypt(record, key)))
        assertEquals("synthetic-token", SubscriptionCipher.decrypt(bytes, key).getString("access_token"))
        bytes[12] = (bytes[12].toInt() xor 1).toByte()
        assertThrows(javax.crypto.AEADBadTagException::class.java) { SubscriptionCipher.decrypt(bytes, key) }
    }

    companion object {
        private val pair = KeyPairGenerator.getInstance("RSA").apply { initialize(2048) }.generateKeyPair()
        private val rsaKey = pair.public as RSAPublicKey
        private fun encode(bytes: ByteArray) = Base64.getUrlEncoder().withoutPadding().encodeToString(bytes)
        private val keys = JSONArray().put(JSONObject().put("kid", "test").put("kty", "RSA")
            .put("n", encode(rsaKey.modulus.toByteArray())).put("e", encode(rsaKey.publicExponent.toByteArray())))
        private fun token(nonce: String, subject: String): String {
            val now = System.currentTimeMillis() / 1000
            val claims = JSONObject().put("iss", "https://auth.openai.com").put("aud", "issued")
                .put("sub", subject).put("nonce", nonce).put("iat", now).put("exp", now + 3600)
            val input = encode("""{"alg":"RS256","kid":"test"}""".toByteArray()) + "." + encode(claims.toString().toByteArray())
            val signature = Signature.getInstance("SHA256withRSA").apply { initSign(pair.private); update(input.toByteArray()) }
            return "$input.${encode(signature.sign())}"
        }
    }
}
