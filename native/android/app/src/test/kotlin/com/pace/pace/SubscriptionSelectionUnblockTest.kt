package com.pace.pace

import android.content.SharedPreferences
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.lang.reflect.Proxy
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

class SubscriptionSelectionUnblockTest {
    private class Store(expired: Boolean) : SubscriptionStore {
        @Volatile var record: JSONObject? = JSONObject().put("client_id", "synthetic")
            .put("subject", "synthetic").put("scope", "openid chatgpt.tokens.use.direct")
            .put("access_token", "synthetic-original").put("refresh_token", "synthetic-refresh")
            .put("expires_at", if (expired) 0L else System.currentTimeMillis()+3600000)
        var writes = 0
        override fun read() = record
        override fun write(value: JSONObject) { record = value; writes++ }
        override fun clear() { record = null }
    }
    private class Settings {
        val data = mutableMapOf("provider" to "chatgpt")
        val prefs = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences::class.java)) { _, method, args ->
            when (method.name) {
                "getString" -> synchronized(data) { data[args[0]] ?: args[1] }
                "edit" -> {
                    val pending = mutableMapOf<String,String>()
                    Proxy.newProxyInstance(javaClass.classLoader,arrayOf(SharedPreferences.Editor::class.java)) { editor, action, pair ->
                        when(action.name) {
                            "putString" -> { pending[pair[0] as String]=pair[1] as String;editor }
                            "commit" -> { synchronized(data) { data.putAll(pending) };true }
                            else -> error(action.name)
                        }
                    }
                }
                else -> error(method.name)
            }
        } as SharedPreferences
    }
    private val custom = mapOf("provider" to "custom", "baseUrl" to "https://synthetic.invalid/v1",
        "model" to "synthetic-custom", "protocol" to "anthropic_messages", "promptCache" to true,
        "apiKey" to "synthetic-key")
    private fun visible() = JSONArray().put(JSONObject().put("slug","synthetic-subscription").put("visibility","list"))
    private fun assistant(settings: Settings, subscription: ChatGptSubscription) =
        LocalAssistant(settings.prefs, {settings.prefs}, subscription, encryptKeyOverride = { "synthetic-encrypted" })

    @Test fun stalledRefreshDoesNotHoldStatusCancelOrActualCustomCommitAndLateTokenIsDiscarded() {
        val store=Store(true);val prefs=Settings()
        val entered=CountDownLatch(1);val release=CountDownLatch(1)
        val subscription=ChatGptSubscription(store,"synthetic",{},http={_,_ ->
            entered.countDown();check(release.await(5,TimeUnit.SECONDS))
            JSONObject().put("access_token","synthetic-late").put("expires_in",3600)
        }, modelHttp={ visible() })
        val a=assistant(prefs,subscription)
        val pool=Executors.newFixedThreadPool(2)
        try {
            val old=pool.submit<Map<String,Any?>> { a.request("provider_models", emptyMap()) }
            assertTrue(entered.await(2,TimeUnit.SECONDS))
            val status=pool.submit<Map<String,Any?>>{a.request("provider_get",emptyMap())}.get(1,TimeUnit.SECONDS)
            assertEquals("chatgpt",status["provider"])
            val saved=pool.submit<Map<String,Any?>>{a.request("provider_set",custom)}.get(1,TimeUnit.SECONDS)
            assertEquals("custom",saved["provider"]);assertEquals("synthetic-custom",prefs.data["model"])
            assertEquals("anthropic_messages",prefs.data["protocol"]);assertEquals("true",prefs.data["prompt_cache"])
            assertEquals("synthetic-encrypted",prefs.data["key"])
            release.countDown()
            assertThrows(java.util.concurrent.ExecutionException::class.java){old.get(2,TimeUnit.SECONDS)}
            assertEquals(0,store.writes)
            assertEquals("synthetic-original",store.record!!.getString("access_token"))
            assertEquals("custom",a.request("provider_get",emptyMap())["provider"])
        } finally { release.countDown();pool.shutdownNow() }
    }

    @Test fun stalledModelListCannotOverwriteNewProviderOrScopeAndCacheSaveIsLocal() {
        val store=Store(false);val prefs=Settings()
        val entered=CountDownLatch(1);val release=CountDownLatch(1)
        val subscription=ChatGptSubscription(store,"synthetic",{},http={_,_->error("no network")},
            modelHttp={entered.countDown();check(release.await(5,TimeUnit.SECONDS));visible()})
        val a=assistant(prefs,subscription)
        val pool=Executors.newFixedThreadPool(2)
        try {
            val first="acct_"+"a".repeat(32);val second="acct_"+"b".repeat(32)
            a.switchScope(first,1)
            val old=pool.submit<Map<String,Any?>>{a.request("provider_models",emptyMap(),first,1)}
            assertTrue(entered.await(2,TimeUnit.SECONDS))
            assertThrows(IllegalStateException::class.java){subscription.models()}
            a.switchScope(second,2)
            assertThrows(IllegalStateException::class.java){a.request("provider_set",custom,first,1)}
            val saved=pool.submit<Map<String,Any?>>{a.request("provider_set",custom,second,2)}.get(1,TimeUnit.SECONDS)
            assertEquals("custom",saved["provider"])
            release.countDown()
            assertThrows(java.util.concurrent.ExecutionException::class.java){old.get(2,TimeUnit.SECONDS)}
            assertEquals(emptyList<Any>(),a.request("provider_get",emptyMap(),second,2)["chatgptModels"])
            a.request("provider_models",emptyMap(),second,2)
            val selected=a.request("provider_set",mapOf("provider" to "chatgpt","model" to "synthetic-subscription"),second,2)
            assertEquals("chatgpt",selected["provider"])
            assertEquals("synthetic-subscription",prefs.data["chatgpt_model"])
        } finally { release.countDown();pool.shutdownNow() }
    }

    @Test fun logoutClearsImmediatelyWhileRemoteRevokeIsSlowAndDoesNotRecreateCredentials() {
        val store=Store(false)
        val entered=CountDownLatch(1);val release=CountDownLatch(1)
        val subscription=ChatGptSubscription(store,"synthetic",{},http={url,_ ->
            if (url.endsWith("openid-configuration")) {
                entered.countDown();check(release.await(5,TimeUnit.SECONDS))
                JSONObject().put("revocation_endpoint","https://auth.openai.com/synthetic-revoke")
            } else JSONObject()
        })
        val a=assistant(Settings(),subscription)
        try {
            assertFalse(a.request("provider_logout",emptyMap())["success"] as Boolean)
            assertTrue(entered.await(2,TimeUnit.SECONDS))
            assertNull(store.record);assertEquals("login",subscription.snapshot().first)
            assertEquals("custom",a.request("provider_set",custom)["provider"])
            assertTrue(subscription.startLogin().contains("稍后"))
        } finally { release.countDown() }
    }
}
