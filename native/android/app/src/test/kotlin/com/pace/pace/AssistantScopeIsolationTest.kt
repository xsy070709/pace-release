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

class AssistantScopeIsolationTest {
    private val buckets = mutableMapOf<String, MutableMap<String, String>>()
    private val failBuckets = mutableSetOf<String>()
    private val proxies = mutableMapOf<String, SharedPreferences>()

    private fun prefsFor(name: String): SharedPreferences = proxies.getOrPut(name) {
        val store = buckets.getOrPut(name) { mutableMapOf() }
        Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences::class.java)) { _, method, args ->
            when (method.name) {
                "getString" -> store[args[0]] ?: args[1]
                "edit" -> {
                    val pending = mutableMapOf<String, String>()
                    Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences.Editor::class.java)) { editor, action, pair ->
                        when (action.name) {
                            "putString" -> { pending[pair[0] as String] = pair[1] as String; editor }
                            // Android mutates the in-memory map before disk commit can fail.
                            "commit" -> { store.putAll(pending); name !in failBuckets }
                            else -> error(action.name)
                        }
                    }
                }
                else -> error(method.name)
            }
        } as SharedPreferences
    }

    private val scopeA = "acct_" + "a".repeat(32)
    private val scopeB = "acct_" + "b".repeat(32)
    private val scopeA2 = "acct_" + "c".repeat(32)

    private fun newAssistant(model: ((String) -> Map<String, Any?>)? = null) = LocalAssistant(
        preferences = prefsFor("pace_assistant"),
        scopePreferences = { scope ->
            if (scope == LocalAssistant.LOCAL_SCOPE) prefsFor("pace_assistant")
            else prefsFor("pace_assistant_$scope")
        },
        previewModel = model
    )

    private fun chat(assistant: LocalAssistant, scope: String, epoch: Long, text: String) =
        assistant.request("assistant_preview", mapOf("text" to text), scope = scope, epoch = epoch)

    private fun state(assistant: LocalAssistant, scope: String, epoch: Long) =
        assistant.request("assistant_state", emptyMap(), scope = scope, epoch = epoch)

    private fun reopenedReceipt(): Map<*, *> {
        val messages = newAssistant().request("assistant_state", emptyMap())["messages"] as List<*>
        assertFalse(messages.toString().contains("calendar_turn"))
        return (messages.last() as Map<*, *>)["calendar_write"] as Map<*, *>
    }

    private fun previewAssistant() = newAssistant { text ->
        val rows = if (text == "两项预览") (0..1).map { mapOf("kind" to "add", "id" to it) } else emptyList()
        LocalPreview("行，给你记上了。", rows, emptyList()).reply()
    }

    private fun record(token: Any?, outcome: String, selected: Any = 1) = mapOf(
        "thread" to "默认", "turn" to token, "state" to outcome, "count" to selected)

    @Test fun calendarResultIsSeparateFromProseAndBoundToConfirmedCount() {
        val assistant = previewAssistant()
        fun write(body: Map<String, Any?>) = assistant.request("calendar_receipt", body)
        for (text in listOf("把答辩放到12月23日19:00。", "查一下答辩，顺便把它放到明晚七点。", "今天天气如何？")) {
            val result = assistant.request("assistant_preview", mapOf("text" to text))
            assertEquals(mapOf("state" to "not_written", "editable_count" to 0, "count" to 0), reopenedReceipt())
            assertThrows(IllegalArgumentException::class.java) { write(record(result["calendar_turn"], "saving")) }
        }
        val turn = assistant.request("assistant_preview", mapOf("text" to "两项预览"))["calendar_turn"]
        assertEquals(2, reopenedReceipt()["editable_count"])
        for (n in listOf(0, 3, -1, true, "1", 1.0, Long.MAX_VALUE)) {
            assertThrows(IllegalArgumentException::class.java) { write(record(turn, "saving", n)) }
        }
        assertThrows(IllegalArgumentException::class.java) { write(record(turn, "saved")) }
        assertThrows(IllegalArgumentException::class.java) { write(record(turn, "saving") + ("notes" to "已保存")) }
        write(record(turn, "saving", 2))
        assertEquals("saving", reopenedReceipt()["state"])
        assertThrows(IllegalArgumentException::class.java) { write(record(turn, "saved")) }
        write(record(turn, "failed", 2))
        assertEquals("failed", reopenedReceipt()["state"])
        write(record(turn, "saving"))
        write(record(turn, "saved"))
        assertEquals(mapOf("state" to "saved", "editable_count" to 2, "count" to 1), reopenedReceipt())
        assertThrows(IllegalArgumentException::class.java) { write(record(turn, "saving")) }
    }

    @Test fun calendarHandlesCannotCrossTurnsAccountsOrMigration() {
        val assistant = previewAssistant()
        fun draft() = assistant.request("assistant_preview", mapOf("text" to "两项预览"))["calendar_turn"]
        val stale = draft()
        val pending = draft()
        assertThrows(IllegalArgumentException::class.java) {
            assistant.request("calendar_receipt", record(stale, "saving"))
        }
        assistant.switchScope(scopeA, 1L)
        assistant.request("assistant_migrate_legacy", emptyMap(), scopeA, 1L)
        assertFalse(buckets["pace_assistant_$scopeA"].toString().contains("calendar_turn"))
        assertThrows(IllegalArgumentException::class.java) {
            assistant.request("calendar_receipt", record(pending, "saving"), scopeA, 1L)
        }
        assistant.switchScope("local", 2L)
        assertThrows(IllegalStateException::class.java) {
            assistant.request("calendar_receipt", record(pending, "saving"), "local", 0L)
        }
        assistant.request("calendar_receipt", record(pending, "saving"), "local", 2L)
        failBuckets.add("pace_assistant")
        assertThrows(IllegalStateException::class.java) {
            assistant.request("calendar_receipt", record(pending, "saved"), "local", 2L)
        }
        failBuckets.clear()
        assertEquals("saving", reopenedReceipt()["state"])
        assistant.request("calendar_receipt", record(pending, "unknown"), "local", 2L)
        assertEquals("unknown", reopenedReceipt()["state"])
        chat(assistant, "local", 2L, "清空当前对话")
        assertTrue((state(assistant, "local", 2L)["messages"] as List<*>).isEmpty())
        assertFalse(buckets["pace_assistant"].toString().contains(pending as String))
    }

    @Test fun exportsOnlyFinishedScopedTurnsWithoutConfirmationHandles() {
        val app = previewAssistant()
        val op = "assistant_history_sync"
        assertThrows(IllegalArgumentException::class.java) { app.request(op, emptyMap()) }
        chat(app, "local", 0L, "旧对话")
        app.switchScope(scopeA, 1L)
        app.request("assistant_migrate_legacy", emptyMap(), scopeA, 1L)
        fun read() = app.request(op, emptyMap(), scopeA, 1L)
        assertTrue((read()["rows"] as Map<*, *>).isEmpty())
        val token = chat(app, scopeA, 1L, "两项预览")["calendar_turn"]
        val id = (read()["pending"] as List<*>).single()
        assertTrue((read()["rows"] as Map<*, *>).isEmpty())
        app.request("calendar_receipt", record(token, "saving"), scopeA, 1L)
        assertTrue((read()["rows"] as Map<*, *>).isEmpty())
        app.request("calendar_receipt", record(token, "saved"), scopeA, 1L)
        val before = read()
        assertFalse(before.toString().contains(token as String))
        assertFalse(before.toString().contains("旧对话"))
        val row = (before["rows"] as Map<*, *>)[id] as Map<*, *>
        assertEquals("saved", (row["calendar_write"] as Map<*, *>)["state"])
        chat(app, scopeA, 1L, "记住 会议偏好=上午")
        val stale = mapOf("stamp" to before["stamp"], "changes" to emptyList<Any>())
        assertEquals(false, app.request(op, stale, scopeA, 1L)["applied"])
        app.switchScope(scopeB, 2L)
        assertThrows(IllegalStateException::class.java) { read() }
        assertTrue((app.request(op, emptyMap(), scopeB, 2L)["rows"] as Map<*, *>).isEmpty())
    }

    @Test fun importedHistoryIsReadOnlyAndDoesNotReplaceALocalPreviewOrRevealForgottenFacts() {
        val app = previewAssistant()
        app.switchScope(scopeA, 1L)
        val local = chat(app, scopeA, 1L, "两项预览")["calendar_turn"]
        val op = "assistant_history_sync"
        fun read() = app.request(op, emptyMap(), scopeA, 1L)
        fun sync(vararg changes: Map<String, Any?>) = app.request(op,
            mapOf("stamp" to read()["stamp"], "changes" to changes.toList()), scopeA, 1L)
        val turn = java.util.UUID.randomUUID().toString()
        val fact = java.util.UUID.randomUUID().toString()
        fun edit(id: String, kind: String, row: Map<String, Any>) = mapOf("id" to id,
            "base" to mapOf("kind" to kind, "version" to 1, "digest" to "e".repeat(64)), "row" to row + ("kind" to kind))
        val memory = edit(fact, "memory", mapOf("key" to "偏好", "value" to "蓝色"))
        val row = mapOf("thread_name" to "默认", "user" to "喜欢蓝色", "assistant" to "行，给你记上了。",
            "calendar_write" to mapOf("state" to "not_written", "count" to 0, "editable_count" to 0))
        val expected = read()
        assertThrows(IllegalArgumentException::class.java) {
            sync(memory, edit(turn, "assistant_turn", row + ("calendar_turn" to turn)))
        }
        assertEquals(expected, read())
        failBuckets.add("pace_assistant_$scopeA")
        assertThrows(IllegalStateException::class.java) { sync(memory) }
        failBuckets.clear()
        assertEquals(expected, read())
        repeat(2) { assertEquals(true, sync(memory, edit(turn, "assistant_turn", row))["applied"]) }
        val reopened = previewAssistant()
        reopened.switchScope(scopeA, 1L)
        val messages = state(reopened, scopeA, 1L)["messages"] as List<*>
        assertEquals(4, messages.size)
        val answer = messages.last() as Map<*, *>
        assertEquals(true, answer["synced"])
        assertEquals("not_written", (answer["calendar_write"] as Map<*, *>)["state"])
        assertThrows(IllegalArgumentException::class.java) {
            app.request("calendar_receipt", record(turn, "saving"), scopeA, 1L)
        }
        app.request("calendar_receipt", record(local, "saving"), scopeA, 1L)
        app.request("calendar_receipt", record(local, "saved"), scopeA, 1L)
        chat(app, scopeA, 1L, "记住 偏好=红色")
        assertFalse(read().toString().contains("蓝色"))
        sync(mapOf("id" to fact, "base" to null))
        assertTrue((state(app, scopeA, 1L)["memories"] as List<*>).isEmpty())
        chat(app, scopeA, 1L, "确认清空全部记忆")
        assertTrue((read()["rows"] as Map<*, *>).isEmpty())
        assertEquals(setOf(turn), (read()["base"] as Map<*, *>).keys)
    }

    @Test fun displayOrderBackfillsOldRowsWithoutRewritingLocalTurnsOrPendingHandles() {
        val app = previewAssistant()
        app.switchScope(scopeA, 1L)
        val op = "assistant_history_sync"
        fun read() = app.request(op, emptyMap(), scopeA, 1L)
        fun apply(vararg changes: Map<String, Any>) = app.request(op,
            mapOf("stamp" to read()["stamp"], "changes" to changes.toList()), scopeA, 1L)
        val thread = java.util.UUID.randomUUID().toString()
        val base = mapOf("kind" to "assistant_turn", "version" to 1, "digest" to "a".repeat(64))
        fun meta(position: Any) = base + mapOf("thread_id" to thread, "position" to position)
        fun remote(id: String, name: String, position: Long) = mapOf("id" to id, "base" to meta(position),
            "row" to mapOf("kind" to "assistant_turn", "thread_name" to "默认",
                "user" to name, "assistant" to "reply-$name"))
        chat(app, scopeA, 1L, "本机后发")
        val local = (read()["rows"] as Map<*, *>).keys.single() as String
        apply(mapOf("id" to local, "base" to base))
        val pending = chat(app, scopeA, 1L, "两项预览")["calendar_turn"]
        val a = "11111111-1111-4111-8111-111111111111"
        val b = "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee"
        apply(remote(b, "B", 1), remote(a, "A", 1))
        val old = read()
        for (invalid in listOf(meta(0), meta(1.0), meta(true), meta(9007199254740992L),
            meta(1) - "thread_id", meta(1) + ("thread_id" to "wrong"), meta(1) + ("version" to 0))) {
            assertThrows(IllegalArgumentException::class.java) { apply(mapOf("id" to local, "base" to invalid)) }
            assertEquals(old, read())
        }
        apply(mapOf("id" to local, "base" to meta(2)))
        assertEquals(old["rows"], read()["rows"])
        val reopened = previewAssistant()
        reopened.switchScope(scopeA, 1L)
        val messages = state(reopened, scopeA, 1L)["messages"] as List<*>
        assertEquals(listOf("A", "reply-A", "两项预览", "行，给你记上了。", "B", "reply-B", "本机后发", "行，给你记上了。"),
            messages.map { (it as Map<*, *>)["text"] })
        assertFalse(messages.toString().contains("displayId"))
        assertFalse(messages.toString().contains(thread))
        assertNull((messages.last() as Map<*, *>)["synced"])
        reopened.request("calendar_receipt", record(pending, "saving"), scopeA, 1L)
        reopened.request("calendar_receipt", record(pending, "saved"), scopeA, 1L)
        // Import oldest last, after crossing the 20-turn display boundary.
        val more = (24L downTo 3L).map { remote(java.util.UUID.randomUUID().toString(), "q$it", it) }
        apply(*more.toTypedArray())
        val page = state(reopened, scopeA, 1L)["messages"] as List<*>
        assertEquals((5..24).flatMap { listOf("q$it", "reply-q$it") }, page.map { (it as Map<*, *>)["text"] })
    }

    @Test fun workspaceReceiptUsesAnAggregateWithoutIdsOrLocalToolReferences() {
        val app = previewAssistant()
        val op = "assistant_history_sync"
        app.switchScope(scopeA, 1L)
        val body = mapOf("thread" to "默认", "version" to 0, "entity" to "task", "action" to "link",
            "ids" to listOf(87654321, 87654322))
        val saved = app.request("workspace_receipt", body, scopeA, 1L)
        assertTrue(saved["receipt"].toString().contains("#87654321"))
        val rows = app.request(op, emptyMap(), scopeA, 1L)["rows"] as Map<*, *>
        assertFalse(rows.toString().contains("8765432"))
        val item = rows.entries.single()
        val proof = mapOf("entity" to "task", "action" to "link", "count" to 2)
        val aggregate = mapOf("kind" to "assistant_turn", "thread_name" to "默认", "user" to "工作区操作",
            "assistant" to "工作区回执", "workspace_write" to proof)
        assertEquals(aggregate, item.value)
        app.switchScope(scopeB, 2L)
        fun read() = app.request(op, emptyMap(), scopeB, 2L)
        fun sync(value: Map<String, Any>) = app.request(op, mapOf("stamp" to read()["stamp"], "changes" to listOf(
            mapOf("id" to item.key, "base" to mapOf("version" to 1, "digest" to "d".repeat(64), "kind" to "assistant_turn"),
                "row" to aggregate + ("workspace_write" to value)))), scopeB, 2L)
        for (invalid in listOf(proof + ("ids" to listOf(1, 2)), proof + ("action" to "append"),
            proof + ("count" to true), proof + ("count" to 21))) {
            assertThrows(IllegalArgumentException::class.java) { sync(invalid) }
        }
        assertTrue((read()["rows"] as Map<*, *>).isEmpty())
        assertEquals(true, sync(proof)["applied"])
        assertEquals(rows, read()["rows"])
        val state = state(app, scopeB, 2L)
        val last = (state["messages"] as List<*>).last() as Map<*, *>
        assertEquals("原设备已保存 · 关联项目 · 任务 2 项", last["text"])
        assertEquals(true, last["workspace"])
        assertEquals(true, last["synced"])
        assertEquals(0L, state["workspaceVersion"])
        val data = buckets.getValue("pace_assistant_$scopeB").getValue("data")
        assertFalse(data.contains("workspaceRecent"))
        assertFalse(data.contains("8765432"))
    }

    @Test fun anotherDeviceCannotRedirectAPreviousLocalWorkspaceReference() {
        val app = previewAssistant()
        app.switchScope(scopeA, 1L)
        app.request("workspace_receipt", mapOf("thread" to "默认", "version" to 0, "entity" to "note",
            "action" to "create", "ids" to listOf(217)), scopeA, 1L)
        fun hasRecent() = buckets.getValue("pace_assistant_$scopeA").getValue("data").contains("workspaceRecent")
        fun insert(thread: String) {
            val op = "assistant_history_sync"
            val stamp = app.request(op, emptyMap(), scopeA, 1L)["stamp"]
            val row = mapOf("kind" to "assistant_turn", "thread_name" to thread,
                "user" to "new", "assistant" to "reply")
            val edit = mapOf("id" to java.util.UUID.randomUUID().toString(), "row" to row, "base" to
                mapOf("version" to 1, "kind" to "assistant_turn", "digest" to "a".repeat(64)))
            assertEquals(true, app.request(op, mapOf("stamp" to stamp, "changes" to listOf(edit)), scopeA, 1L)["applied"])
        }
        assertTrue(hasRecent())
        insert("其它")
        assertTrue(hasRecent())
        insert("默认")
        assertFalse(hasRecent())
    }

    @Test fun isolatesAnonymousAndAccountsWithoutLeakingOrAutoImportingLegacy() {
        val assistant = newAssistant()
        assistant.switchScope(LocalAssistant.LOCAL_SCOPE, 0L)
        chat(assistant, LocalAssistant.LOCAL_SCOPE, 0L, "记住 匿名记忆=本地旧值")
        chat(assistant, LocalAssistant.LOCAL_SCOPE, 0L, "新对话 匿名会话")

        // Switch to account A: must not see anonymous data, must expose legacyAvailable.
        assistant.switchScope(scopeA, 1L)
        val a0 = state(assistant, scopeA, 1L)
        assertEquals("默认", a0["current"])
        assertEquals(emptyList<Any>(), a0["memories"])
        assertEquals(true, a0["legacyAvailable"])

        chat(assistant, scopeA, 1L, "记住 A记忆=账号甲")
        chat(assistant, scopeA, 1L, "新对话 甲项目")

        // Switch to account B and same-name different-server account A2.
        assistant.switchScope(scopeB, 2L)
        assertEquals(emptyList<Any>(), state(assistant, scopeB, 2L)["memories"])
        chat(assistant, scopeB, 2L, "记住 B记忆=账号乙")

        assistant.switchScope(scopeA2, 3L)
        assertEquals(emptyList<Any>(), state(assistant, scopeA2, 3L)["memories"])

        // Switch back to A: A's own history and memories are restored.
        assistant.switchScope(scopeA, 4L)
        val aRestored = state(assistant, scopeA, 4L)
        assertEquals("甲项目", aRestored["current"])
        assertEquals(listOf(mapOf("key" to "A记忆", "value" to "账号甲")), aRestored["memories"])
        assertEquals(false, aRestored["legacyAvailable"])

        // Switch back to local: anonymous data is still intact.
        assistant.switchScope(LocalAssistant.LOCAL_SCOPE, 5L)
        val localRestored = state(assistant, LocalAssistant.LOCAL_SCOPE, 5L)
        assertEquals("匿名会话", localRestored["current"])
        assertEquals(listOf(mapOf("key" to "匿名记忆", "value" to "本地旧值")), localRestored["memories"])
    }

    @Test fun rejectsInvalidScopesAndStaleScopeOrEpochIncludingABA() {
        val assistant = newAssistant()
        assistant.switchScope(scopeA, 1L)
        for (bad in listOf("", "../x", "alice", "acct_123", "acct_" + "Z".repeat(32))) {
            assertThrows(IllegalArgumentException::class.java) {
                assistant.switchScope(bad, 2L)
            }
        }
        // Stale request from epoch 1 after A -> B -> A (epoch 3) must fail and not write.
        assistant.switchScope(scopeB, 2L)
        assistant.switchScope(scopeA, 3L)
        assertThrows(IllegalStateException::class.java) {
            chat(assistant, scopeA, 1L, "记住 迟到=不应写入")
        }
        assertEquals(emptyList<Any>(), state(assistant, scopeA, 3L)["memories"])

        // In-flight workspace proposal from A invalidated by A -> B -> A before completion.
        val protocol = WorkspaceProtocol(prefsFor("pace_assistant_$scopeA")) {
            assistant.isScopeActive(scopeA, 3L)
        }
        val st = state(assistant, scopeA, 3L)
        val body = mapOf(
            "thread" to st["current"],
            "version" to st["workspaceVersion"],
            "today" to "2026-12-31",
            "text" to "新建倒数日「元旦」到明天"
        )
        val args = JSONObject().put("entity", "countdown").put("action", "create")
            .put("target", "").put("title", "元旦").put("detail", "").put("date", "2027-01-01").put("project", "")
        val call = JSONObject().put("id", "one").put("type", "function").put("function",
            JSONObject().put("name", "preview_workspace").put("arguments", args.toString()))
        val modelReply = JSONObject().put("tool_calls", JSONArray().put(call))

        assertThrows(IllegalStateException::class.java) {
            protocol.proposal(body) { _, _ ->
                // Simulate A -> B -> A switch while waiting for model response.
                assistant.switchScope(scopeB, 4L)
                assistant.switchScope(scopeA, 5L)
                modelReply
            }
        }
    }

    @Test fun explicitLegacyMigrationPreservesLocalAndHandlesFailureSafely() {
        val assistant = newAssistant()
        assistant.switchScope(LocalAssistant.LOCAL_SCOPE, 0L)
        chat(assistant, LocalAssistant.LOCAL_SCOPE, 0L, "记住 旧规则=上午专注")
        chat(assistant, LocalAssistant.LOCAL_SCOPE, 0L, "新对话 旧主题")

        // Cannot migrate local into local.
        assertThrows(IllegalArgumentException::class.java) {
            assistant.request("assistant_migrate_legacy", emptyMap(), scope = LocalAssistant.LOCAL_SCOPE, epoch = 0L)
        }

        // Failure on target write must not lose local data.
        assistant.switchScope(scopeA, 1L)
        failBuckets.add("pace_assistant_$scopeA")
        assertThrows(IllegalStateException::class.java) {
            assistant.request("assistant_migrate_legacy", emptyMap(), scope = scopeA, epoch = 1L)
        }
        assertEquals(emptyList<Any>(), state(assistant, scopeA, 1L)["memories"])
        assertEquals("默认", state(assistant, scopeA, 1L)["current"])
        failBuckets.remove("pace_assistant_$scopeA")

        // Succeeds cleanly once writable.
        val migrated = assistant.request("assistant_migrate_legacy", emptyMap(), scope = scopeA, epoch = 1L)
        assertEquals("旧主题", migrated["current"])
        assertEquals(listOf(mapOf("key" to "旧规则", "value" to "上午专注")), migrated["memories"])
        assertEquals(false, migrated["legacyAvailable"])

        // Local still holds original untouched copy.
        assistant.switchScope(LocalAssistant.LOCAL_SCOPE, 2L)
        assertEquals("旧主题", state(assistant, LocalAssistant.LOCAL_SCOPE, 2L)["current"])

        // Target already has data -> refuse overwrite.
        assistant.switchScope(scopeB, 3L)
        chat(assistant, scopeB, 3L, "记住 B已有=原值")
        assertThrows(IllegalArgumentException::class.java) {
            assistant.request("assistant_migrate_legacy", emptyMap(), scope = scopeB, epoch = 3L)
        }
    }

    @Test fun destroyedActivityDiscardsLateModelReplyAndQueuedWritesAcrossInstances() {
        val waiting = CountDownLatch(1)
        val release = CountDownLatch(1)
        val executor = Executors.newSingleThreadExecutor()
        val old = newAssistant {
            waiting.countDown()
            check(release.await(10, TimeUnit.SECONDS))
            mapOf("notes" to "迟到的答复")
        }
        val lifecycle = AssistantLifecycle()
        lifecycle.attach(old)
        old.switchScope(scopeA, 1L)
        val receipt = mapOf("thread" to "默认", "version" to 0L,
            "entity" to "note", "action" to "create", "ids" to listOf(7))
        try {
            val late = executor.submit<Throwable?> {
                runCatching { chat(old, scopeA, 1L, "我叫合成甲") }.exceptionOrNull()
            }
            assertTrue(waiting.await(10, TimeUnit.SECONDS))
            val queued = executor.submit<Throwable?> {
                runCatching { old.request("workspace_receipt", receipt, scopeA, 1L) }.exceptionOrNull()
            }
            val sameBucket = buckets.getValue("pace_assistant_$scopeA").toMap()
            executor.shutdown()
            // Simulate the old Activity being destroyed while the model is blocked.
            lifecycle.detach(old)
            val next = newAssistant()
            lifecycle.attach(next)
            next.switchScope(scopeB, 1L)
            release.countDown()
            assertEquals(WorkspaceProtocol.STALE, late.get(10, TimeUnit.SECONDS)?.message)
            assertEquals(WorkspaceProtocol.STALE, queued.get(10, TimeUnit.SECONDS)?.message)
            assertEquals(sameBucket, buckets.getValue("pace_assistant_$scopeA"))
            fun assertClean(scope: String, epoch: Long) {
                val value = state(next, scope, epoch)
                assertEquals(emptyList<Any>(), value["messages"])
                assertEquals(emptyList<Any>(), value["memories"])
                assertEquals(0L, value["workspaceVersion"])
            }
            assertClean(scopeB, 1L)
            // Engine recreation may start the epoch counter at exactly the old value.
            next.switchScope(scopeA, 1L)
            assertClean(scopeA, 1L)
            assertThrows(IllegalStateException::class.java) { old.switchScope(scopeA, 1L) }
            assertThrows(IllegalStateException::class.java) { chat(old, scopeA, 1L, "记住 旧回调=拒绝") }
            next.request("workspace_receipt", receipt, scopeA, 1L)
            chat(next, scopeA, 1L, "记住 新实例=可用")
            val saved = state(next, scopeA, 1L)
            assertEquals(2, (saved["messages"] as List<*>).size)
            assertEquals(listOf(mapOf("key" to "新实例", "value" to "可用")), saved["memories"])
        } finally {
            release.countDown()
            executor.shutdownNow()
        }
    }

    @Test fun reattachBeforeDestroyInvalidatesOldInstanceEvenWithTheSameEpoch() {
        val lifecycle = AssistantLifecycle()
        val old = newAssistant()
        val replacement = newAssistant()
        lifecycle.attach(old)
        old.switchScope(scopeA, 3L)
        lifecycle.attach(replacement)
        replacement.switchScope(scopeA, 3L)
        assertFalse(lifecycle.owns(old))
        assertFalse(old.isScopeActive(scopeA, 3L))
        assertThrows(IllegalStateException::class.java) {
            old.request("assistant_state", emptyMap(), scopeA, 3L)
        }
        lifecycle.detach(old)
        lifecycle.detach(old)
        assertTrue(lifecycle.owns(replacement))
        assertTrue(replacement.isScopeActive(scopeA, 3L))
        lifecycle.detach(replacement)
        assertFalse(replacement.isScopeActive(scopeA, 3L))
    }

    @Test fun rejectsMissingPartialAndStaleProviderIdentity() {
        val assistant = newAssistant()
        assistant.switchScope(scopeA, 2L)
        assertThrows(IllegalArgumentException::class.java) {
            assistant.request("assistant_state", emptyMap())
        }
        assertThrows(IllegalArgumentException::class.java) {
            assistant.request("assistant_state", emptyMap(), scope = scopeA)
        }
        assertThrows(IllegalStateException::class.java) {
            assistant.request("provider_get", emptyMap(), scope = scopeA, epoch = 1L)
        }
    }

    @Test fun deviceLevelProviderSettingsAreSharedAndNeverCopiedIntoAccountBuckets() {
        buckets.getOrPut("pace_assistant") { mutableMapOf() }.apply {
            put("provider", "custom")
            put("base", "https://example.org/v1")
            put("model", "synth-android")
            put("key", "encrypted-placeholder")
        }
        val assistant = newAssistant()
        assistant.switchScope(scopeA, 1L)
        val statusA = assistant.request("provider_get", emptyMap(), scope = scopeA, epoch = 1L)
        assertEquals("synth-android", statusA["model"])
        assertEquals(true, statusA["hasKey"])
        assertEquals(true, statusA["deviceLevel"])

        chat(assistant, scopeA, 1L, "记住 测试=值")
        val accountDump = buckets["pace_assistant_$scopeA"].toString()
        assertFalse(accountDump.contains("encrypted-placeholder"))
        assertFalse(accountDump.contains("synth-android"))
    }
}
