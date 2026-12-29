package com.pace.pace

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.AtomicFile
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.math.BigInteger
import java.net.HttpURLConnection
import java.net.InetAddress
import java.net.ServerSocket
import java.net.SocketTimeoutException
import java.net.URI
import java.net.URL
import java.net.URLEncoder
import java.security.KeyFactory
import java.security.KeyStore
import java.security.MessageDigest
import java.security.SecureRandom
import java.security.Signature
import java.security.spec.RSAPublicKeySpec
import java.util.Timer
import java.util.UUID
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import kotlin.concurrent.schedule
import kotlin.io.encoding.Base64

private object SubscriptionHttp {
    fun form(fields: Map<String, String>) = fields.entries.joinToString("&") {
        "${URLEncoder.encode(it.key, "UTF-8")}=${URLEncoder.encode(it.value, "UTF-8")}"
    }

    fun json(url: String, fields: Map<String, String>? = null, token: String? = null): JSONObject {
        val connection = (URL(url).openConnection() as HttpURLConnection).apply {
            connectTimeout = 10_000
            readTimeout = 30_000
            instanceFollowRedirects = false
            token?.let { setRequestProperty("Authorization", "Bearer $it") }
        }
        try {
            if (fields != null) {
                connection.requestMethod = "POST"
                connection.doOutput = true
                connection.setRequestProperty("Content-Type", "application/x-www-form-urlencoded")
                connection.outputStream.use { it.write(form(fields).toByteArray(Charsets.UTF_8)) }
            }
            check(connection.responseCode in 200..299) {
                "服务请求失败（HTTP ${connection.responseCode}），请检查账号权限或重新登录。"
            }
            return JSONObject(connection.inputStream.bufferedReader(Charsets.UTF_8).use { it.readText() }.ifBlank { "{}" })
        } finally {
            connection.disconnect()
        }
    }
}

internal interface SubscriptionStore {
    fun read(): JSONObject?
    fun write(value: JSONObject)
    fun clear()
}

internal object SubscriptionCipher {
    fun decrypt(bytes: ByteArray, key: SecretKey): JSONObject {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, bytes.copyOfRange(0, 12)))
        return JSONObject(String(cipher.doFinal(bytes.copyOfRange(12, bytes.size)), Charsets.UTF_8))
    }

    fun encrypt(value: JSONObject, key: SecretKey): ByteArray {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key)
        return cipher.iv + cipher.doFinal(value.toString().toByteArray(Charsets.UTF_8))
    }
}

private class SubscriptionVault(private val context: Context) : SubscriptionStore {
    private val file = AtomicFile(File(context.noBackupFilesDir, "chatgpt-subscription.enc"))
    private val alias = "pace-chatgpt-subscription"

    private fun key(): SecretKey {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (store.getKey(alias, null) as? SecretKey)?.let { return it }
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").apply {
            init(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).build())
        }.generateKey()
    }

    override fun read(): JSONObject? {
        if (!file.baseFile.exists() && !File(file.baseFile.path + ".bak").exists()) return null
        val bytes = file.openRead().use { it.readBytes() }
        return SubscriptionCipher.decrypt(bytes, key())
    }

    override fun write(value: JSONObject) {
        val bytes = SubscriptionCipher.encrypt(value, key())
        val output = file.startWrite()
        try {
            output.write(bytes)
            file.finishWrite(output)
        } catch (error: Exception) {
            file.failWrite(output)
            throw error
        }
    }

    override fun clear() {
        file.delete()
        context.getSharedPreferences("chatgpt-registration", Context.MODE_PRIVATE)
            .edit().remove("client").remove("subject").commit()
    }
}

internal object SubscriptionIdentity {
    fun verify(jwt: String, client: String, nonce: String, keys: JSONArray, nowSeconds: Long,
               decode: (String) -> ByteArray): JSONObject {
        val parts = jwt.split('.')
        check(parts.size == 3) { "账号凭据格式无效。" }
        val header = JSONObject(String(decode(parts[0]), Charsets.UTF_8))
        check(header.getString("alg") == "RS256") { "不支持的账号签名算法。" }
        val jwk = (0 until keys.length()).map { keys.getJSONObject(it) }.firstOrNull {
            it.optString("kid") == header.getString("kid") && it.optString("kty") == "RSA"
        } ?: error("无法验证账号签名。")
        val key = KeyFactory.getInstance("RSA").generatePublic(RSAPublicKeySpec(
            BigInteger(1, decode(jwk.getString("n"))), BigInteger(1, decode(jwk.getString("e")))
        ))
        val signature = Signature.getInstance("SHA256withRSA").apply {
            initVerify(key)
            update("${parts[0]}.${parts[1]}".toByteArray(Charsets.US_ASCII))
        }
        check(signature.verify(decode(parts[2]))) { "账号签名校验失败。" }
        val claims = JSONObject(String(decode(parts[1]), Charsets.UTF_8))
        val audience = claims.optJSONArray("aud")
        check(claims.getString("iss") == "https://auth.openai.com" &&
            (claims.optString("aud") == client ||
                (audience != null && (0 until audience.length()).any { audience.getString(it) == client })) &&
            claims.getLong("exp") > nowSeconds && claims.getLong("iat") <= nowSeconds + 5 &&
            (!claims.has("nbf") || claims.getLong("nbf") <= nowSeconds + 5) &&
            claims.getString("nonce") == nonce && claims.getString("sub").isNotBlank()) { "账号身份校验失败。" }
        if (audience != null && audience.length() > 1) check(claims.optString("azp") == client)
        return claims
    }
}

/** One owner per process so recreating an Activity cannot orphan an in-flight sign-in. */
internal class ChatGptSubscription(
    private val vault: SubscriptionStore,
    private val host: String,
    private val openBrowser: (String) -> Unit,
    private val http: (String, Map<String, String>?) -> JSONObject = { url, form -> SubscriptionHttp.json(url, form) },
    private val timeoutMillis: Long = 180_000,
    private val elapsed: () -> Long = { android.os.SystemClock.elapsedRealtime() },
    private val foreground: ((() -> Unit) -> LoginSession)? = null,
    private val modelHttp: (String) -> JSONArray = { token -> SubscriptionHttp.json("$RESOURCE/models", token = token).getJSONArray("models") }
) {
    private class Attempt(val deadline: Long, val valid: () -> Boolean) {
        val state = random()
        val nonce = random()
        val verifier = random()
        val server = ServerSocket(0, 4, InetAddress.getByName("127.0.0.1"))
        val redirect = "http://127.0.0.1:${server.localPort}/auth/callback"
        val timer = Timer("pace-login-timeout", true)

        var session: LoginSession? = null

        fun close() {
            session?.close()
            timer.cancel()
            server.close()
        }
    }

    private var pending: Attempt? = null
    private var failed = false
    private var message = ""
    private var authorizationGeneration = 0L
    private var refreshInFlight = false
    private var modelsInFlight = false
    private var revokeInFlight = false
    private var loginWorkers = 0
    @Synchronized fun authorizationEpoch(): Long = authorizationGeneration

    private fun waiting(): Boolean {
        pending?.let {
            if (!it.valid()) { finish(it, "登录请求已取消。", false); return false }
            if (elapsed() < it.deadline) return true
            finish(it, TIMEOUT)
        }
        return false
    }

    @Synchronized fun snapshot(): Pair<String, String> {
        if (waiting()) return "pending" to message
        val saved = try { vault.read() } catch (_: Exception) {
            return "error" to "无法读取本机登录信息，请重新解锁设备后重试。"
        }
        val status = when {
            saved != null -> if (authorized(saved)) "ready" else "limited"
            failed -> "error"
            else -> "login"
        }
        return status to message
    }

    fun startLogin(valid: () -> Boolean = { true }): String {
        val saved: JSONObject?
        val attempt: Attempt
        synchronized(this) {
            if (!valid()) return "登录请求已取消。";
            if (waiting()) return message
            if (loginWorkers >= 2 || revokeInFlight) return "上次订阅操作仍在结束，请稍后重试。"
            authorizationGeneration++
            saved = vault.read()
            attempt = Attempt(elapsed() + timeoutMillis, valid)
            pending = attempt
            message = "请在浏览器完成授权，看到回调提示后切回步调。"
            attempt.timer.schedule(timeoutMillis) { finish(attempt, TIMEOUT) }
            try {
                attempt.session = foreground?.invoke { finish(attempt, INTERRUPTED) }
            } catch (_: Exception) {
                finish(attempt, INTERRUPTED)
                return message
            }
        }
        // Wait outside the subscription lock. Cancellation and service callbacks must stay live.
        if (attempt.session?.awaitStart() == false) finish(attempt, INTERRUPTED)
        return synchronized(this) {
            if (active(attempt)) {
                try {
                    openBrowser(authorizationUrl(attempt, saved))
                    loginWorkers++
                    Thread({
                        try { completeLogin(attempt, saved) }
                        finally { synchronized(this) { loginWorkers-- } }
                    }, "pace-chatgpt-login").start()
                } catch (_: Exception) {
                    finish(attempt, "无法打开浏览器，请检查手机浏览器。")
                }
            }
            message
        }
    }

    private fun authorizationUrl(attempt: Attempt, saved: JSONObject?): String {
        val client = saved?.getString("client_id")
        val params = mutableMapOf(
            "client_id" to (client ?: DYNAMIC_CLIENT), "ext_agent_host_id" to host,
            "response_type" to "code", "redirect_uri" to attempt.redirect,
            "scope" to "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct",
            "resource" to RESOURCE, "state" to attempt.state, "nonce" to attempt.nonce, "code_challenge_method" to "S256",
            "code_challenge" to base64.encode(MessageDigest.getInstance("SHA-256").digest(attempt.verifier.toByteArray(Charsets.US_ASCII)))
        )
        if (client == null) params["agent_name_hint"] = "PACE"
        return "https://auth.openai.com/api/accounts/authorize?${SubscriptionHttp.form(params)}"
    }

    @Synchronized private fun finish(attempt: Attempt, notice: String, error: Boolean = true) {
        if (pending !== attempt) return
        pending = null
        authorizationGeneration++
        attempt.close()
        failed = error
        message = notice
    }

    @Synchronized fun invalidateWaits() {
        authorizationGeneration++
        cancel()
    }

    @Synchronized fun cancel(): String {
        pending?.let { finish(it, "已取消登录。", false) }
        return message
    }

    @Synchronized private fun active(attempt: Attempt): Boolean {
        if (!attempt.valid()) finish(attempt, "登录请求已取消。", false)
        if (elapsed() >= attempt.deadline) finish(attempt, TIMEOUT)
        return pending === attempt
    }

    private fun completeLogin(attempt: Attempt, saved: JSONObject?) {
        var failure = "无法接收浏览器回调，请重试。"
        try {
            val callback = attempt.server.use { server ->
                awaitSubscriptionCallback(server, attempt.state) { attempt.deadline - elapsed() }
            }
            if (!active(attempt)) return
            if ("error" in callback) {
                finish(attempt, if (callback["error"] == "access_denied") "未获授权，请重新登录或选择其他服务。" else "授权失败，请重试。")
                return
            }
            failure = "授权返回的应用标识无效，请重新登录。"
            val savedClient = saved?.getString("client_id")
            val client = callback["client_id"] ?: savedClient ?: error("Missing client")
            check(client.isNotBlank() && client != DYNAMIC_CLIENT && (savedClient == null || client == savedClient))
            failure = "无法换取登录凭据，请检查网络后重新登录。"
            val tokens = http(TOKEN, mapOf(
                "grant_type" to "authorization_code", "client_id" to client,
                "code" to callback.getValue("code"), "code_verifier" to attempt.verifier,
                "redirect_uri" to attempt.redirect, "resource" to RESOURCE
            ))
            if (!active(attempt)) return
            failure = "无法验证账号身份，请检查网络和设备时间后重试。"
            val identity = SubscriptionIdentity.verify(tokens.getString("id_token"), client, attempt.nonce,
                http("https://auth.openai.com/.well-known/jwks.json", null).getJSONArray("keys"),
                System.currentTimeMillis() / 1000, base64::decode)
            if (saved != null && saved.getString("subject") != identity.getString("sub")) {
                finish(attempt, "账号与原有注册不一致，请先退出原账号。")
                return
            }
            check(!tokens.isNull("access_token") && tokens.getString("access_token").isNotBlank() && tokens.getLong("expires_in") > 0)
            tokens.put("client_id", client).put("subject", identity.getString("sub"))
                .put("email", identity.optString("email", "ChatGPT 账号"))
                .put("expires_at", System.currentTimeMillis() + tokens.getLong("expires_in") * 1000)
            failure = "无法保存本机登录凭据，请重试。"
            synchronized(this) {
                if (!active(attempt)) return
                vault.write(tokens)
                finish(attempt, if (authorized(tokens)) "ChatGPT 已登录。" else "已登录，尚未授权使用订阅额度。", false)
            }
        } catch (_: SocketTimeoutException) {
            finish(attempt, TIMEOUT)
        } catch (_: Exception) {
            finish(attempt, failure)
        }
    }

    fun accessToken(): String {
        val generation: Long
        val saved: JSONObject
        synchronized(this) {
            val current = vault.read() ?: error("请先使用 ChatGPT 登录。")
            saved = JSONObject(current.toString())
            requirePermission(saved)
            if (saved.getLong("expires_at") >= System.currentTimeMillis() + 60_000)
                return saved.getString("access_token")
            check(!refreshInFlight) { "订阅正在刷新，请稍后重试。" }
            refreshInFlight = true
            generation = authorizationGeneration
        }
        try {
            // The network must never occupy the vault / status / cancel lock.
            val renewed = http(TOKEN, mapOf("grant_type" to "refresh_token",
                "client_id" to saved.getString("client_id"), "refresh_token" to saved.getString("refresh_token"),
                "resource" to RESOURCE))
            if (!renewed.has("scope")) renewed.put("scope", saved.getString("scope"))
            requirePermission(renewed)
            for (key in listOf("access_token", "refresh_token", "id_token", "scope")) {
                if (renewed.has(key)) saved.put(key, renewed.get(key))
            }
            saved.put("expires_at", System.currentTimeMillis() + renewed.getLong("expires_in") * 1000)
            return synchronized(this) {
                check(generation == authorizationGeneration) { "订阅授权已变化，请重试。" }
                vault.write(saved)
                saved.getString("access_token")
            }
        } finally {
            synchronized(this) { refreshInFlight = false }
        }
    }

    fun models(): JSONArray {
        val generation = synchronized(this) {
            check(!modelsInFlight) { "订阅模型仍在刷新，请稍后重试。" }
            modelsInFlight = true
            authorizationGeneration
        }
        try {
            val result = modelHttp(accessToken())
            synchronized(this) {
                check(generation == authorizationGeneration) { "订阅授权已变化，请重试。" }
            }
            return result
        } finally {
            synchronized(this) { modelsInFlight = false }
        }
    }

    fun logout(): Boolean {
        val saved: JSONObject?
        val generation: Long
        synchronized(this) {
            cancel()
            authorizationGeneration++
            generation = authorizationGeneration
            val captured = runCatching { vault.read()?.let { JSONObject(it.toString()) } }
            saved = captured.getOrNull()
            vault.clear()
            failed = false
            if (saved == null) {
                message = if (revokeInFlight || captured.isFailure) "已清除本机凭据，远程撤销尚未确认。" else "已退出登录。"
                return !revokeInFlight && captured.isSuccess
            }
            message = "已清除本机凭据，远程撤销尚未确认。"
            if (revokeInFlight) return false
            revokeInFlight = true
        }
        // Local logout is complete. A single bounded worker may attempt the
        // remote revoke; it never clears or rewrites subsequently saved data.
        val revoke = saved ?: return true
        Thread({
            val revoked = runCatching {
                val endpoint = http("https://auth.openai.com/.well-known/openid-configuration", null).getString("revocation_endpoint")
                check(URI(endpoint).scheme == "https" && URI(endpoint).host == "auth.openai.com")
                http(endpoint, mapOf("token" to revoke.getString("refresh_token"),
                    "token_type_hint" to "refresh_token", "client_id" to revoke.getString("client_id")))
            }.isSuccess
            synchronized(this) {
                revokeInFlight = false
                if (generation == authorizationGeneration)
                    message = if (revoked) "已退出登录。" else "已清除本机凭据，但未确认远程撤销。"
            }
        }, "pace-chatgpt-revoke").apply { isDaemon = true }.start()
        return false
    }

    private fun requirePermission(tokens: JSONObject) {
        check(authorized(tokens)) { "该账号尚未授权使用 ChatGPT 订阅额度。" }
        check(tokens.getString("access_token").isNotBlank())
    }

    private fun authorized(tokens: JSONObject) = "chatgpt.tokens.use.direct" in tokens.optString("scope").split(' ')

    companion object {
        private const val INTERRUPTED = "登录等待服务不可用，请返回步调后重新登录。"
        private const val TIMEOUT = "登录超时，请重新登录。"
        private const val DYNAMIC_CLIENT = "dynamic_agent_client"
        private val base64 = Base64.UrlSafe.withPadding(Base64.PaddingOption.ABSENT_OPTIONAL)
        private fun random() = base64.encode(ByteArray(32).also { SecureRandom().nextBytes(it) })
        private var instance: ChatGptSubscription? = null

        @Synchronized fun get(context: Context): ChatGptSubscription {
            instance?.let { return it }
            val app = context.applicationContext
            val file = File(app.noBackupFilesDir, "chatgpt-host-id")
            val host = if (file.exists()) file.readText(Charsets.UTF_8) else "urn:uuid:${UUID.randomUUID()}".also {
                file.writeText(it, Charsets.UTF_8)
            }
            return ChatGptSubscription(SubscriptionVault(app), host, openBrowser = { address ->
                app.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(address)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            }, timeoutMillis = 150_000, foreground = { interrupted ->
                LoginForegroundService.prepare(app, interrupted)
            }).also { instance = it }
        }

        const val RESOURCE = "https://api.openai.com/v1"
        const val TOKEN = "https://auth.openai.com/api/accounts/oauth/token"
    }
}
