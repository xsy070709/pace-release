package com.pace.pace

import android.content.SharedPreferences
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.lang.reflect.Proxy

class WorkspaceProtocolTest {
    private val store = mutableMapOf<String, String>()
    private var fail = false
    // Also used by the optional offline Flutter codec replay.
    val prefs = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences::class.java)) {
        _, method, args ->
        when (method.name) {
            "getString" -> store[args[0]] ?: args[1]
            "edit" -> {
                val pending = mutableMapOf<String, String>()
                Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences.Editor::class.java)) {
                    editor, action, pair ->
                    when (action.name) {
                        "putString" -> { pending[pair[0] as String] = pair[1] as String; editor }
                        "commit" -> if (fail) false else { store.putAll(pending); true }
                        else -> error(action.name)
                    }
                }
            }
            else -> error(method.name)
        }
    } as SharedPreferences
    private val assistant = LocalAssistant(prefs)
    private val protocol = WorkspaceProtocol(prefs)
    private fun state() = assistant.request("assistant_state", emptyMap())
    private fun header() = state().let { mapOf("thread" to it["current"], "version" to it["workspaceVersion"]) }
    private fun proposal() = header() + mapOf("today" to "2026-12-31", "text" to "新建倒数日「元旦」到明天")
    private fun receipt(id: Int = 1) = header() + mapOf("entity" to "note", "action" to "create", "ids" to listOf(id))
    private fun record(data: Map<String, Any?>) = assistant.request("workspace_receipt", data)
    private fun args() = JSONObject().put("entity", "countdown").put("action", "create")
        .put("target", "").put("title", "元旦").put("detail", "").put("date", "2027-01-01").put("project", "")
    private fun result(args: JSONObject = args()): JSONObject {
        val call = JSONObject().put("id", "one").put("type", "function").put("function",
            JSONObject().put("name", "preview_workspace").put("arguments", args.toString()))
        return JSONObject().put("tool_calls", JSONArray().put(call)).put("content", "unverified prose")
    }

    @Test fun explicitProposalContainsOnlyTodayTextAndThreeTypedReceipts() {
        store["data"] = JSONObject().put("facts", JSONObject().put("group", "private-fact"))
            .put("threads", JSONObject().put("默认", JSONArray().put(
                JSONObject().put("role", "user").put("text", "private-dialog")))).toString()
        assertEquals(1, state()["workspaceTools"])
        for (i in 1..4) record(receipt(i))
        val before = header()
        val answer = protocol.proposal(proposal()) { messages, tool ->
            assertEquals(2, messages.length())
            assertFalse(messages.toString().contains("private-"))
            val request = JSONObject(messages.getJSONObject(1).getString("content"))
            assertEquals(setOf("today", "recent", "request"), request.keys().asSequence().toSet())
            val recent = request.getJSONArray("recent")
            assertEquals(3, recent.length())
            for (i in 0..2) {
                val entry = recent.getJSONObject(i)
                assertEquals(setOf("entity", "action", "ids"), entry.keys().asSequence().toSet())
                assertEquals(4-i, entry.getJSONArray("ids").getInt(0))
            }
            assertEquals("preview_workspace",tool.getJSONObject("function").getString("name"))
            assertEquals(7,tool.getJSONObject("function").getJSONObject("parameters").getJSONArray("required").length())
            result()
        }
        assertEquals(before, header())
        assertEquals("2027-01-01",(answer["proposal"] as Map<*, *>)["date"])
        assertFalse(answer.toString().contains("unverified"))
        assertEquals(listOf(4L),(answer["previous"] as Map<*, *>)["ids"])
        val retry = WorkspaceProtocol(prefs).proposal(proposal()) { messages, _ ->
            assertEquals(0,JSONObject(messages.getJSONObject(1).getString("content")).getJSONArray("recent").length())
            result()
        }
        assertNull(retry["previous"])
    }

    @Test fun staleVersionThreadAndBadRequestsNeverContactTheModel() {
        val first=proposal()
        record(receipt())
        for (bad in listOf(first, proposal()+("thread" to "other"), proposal()+("today" to "2027-02-29"),
            proposal()+("version" to 1.0), proposal()+("notes" to listOf("hidden")),
            proposal()+("text" to "配对码不能发送"), proposal()+("text" to "a".repeat(4001)))) {
            assertThrows(IllegalArgumentException::class.java) {
                protocol.proposal(bad) { _, _ -> throw AssertionError("unapproved model call") }
            }
        }
        assertThrows(IllegalArgumentException::class.java) {
            assistant.request("workspace_proposal",proposal()+("text" to "测试口令"))
        }
    }

    @Test fun malformedAndWrongEntityToolsNeverCreateReceipts() {
        val a = result()
        val calls = a.getJSONArray("tool_calls")
        calls.put(calls.getJSONObject(0))
        val other = result()
        other.getJSONArray("tool_calls").getJSONObject(0).getJSONObject("function").put("name","preview_changes")
        for (bad in listOf(a,other,JSONObject().put("content","saved"),result(args().put("extra",1)),
            result(args().put("target",123)),result(args().put("entity","task").put("action","delete")),
            result(args().put("entity","project").put("action","append")),
            result(args().put("title"," 前导空格")),result(args().apply { remove("project") }))) {
            assertThrows(IllegalArgumentException::class.java) { protocol.proposal(proposal()) { _, _ -> bad } }
        }
        assertEquals(0L,state()["workspaceVersion"])
        assertEquals(emptyList<Any>(),state()["messages"])
    }

    @Test fun receiptIsAtomicTypedAndBoundToCurrentThreadAndVersion() {
        val first=receipt()
        assertEquals(1L,record(first)["version"])
        assertThrows(IllegalArgumentException::class.java) { record(first) }
        for (bad in listOf(receipt()+("ids" to listOf(1.0)), receipt()+("ids" to listOf(0)),
            receipt()+("ids" to listOf(1,2)),receipt()+("ids" to emptyList<Int>()),
            receipt()+("action" to "delete")+("ids" to listOf(1,1L)),
            receipt()+("action" to "delete")+("ids" to (1..21).toList()),
            receipt()+("action" to "read"),receipt()+("detail" to "private-body"))) {
            assertThrows(IllegalArgumentException::class.java) { record(bad) }
        }
        assertEquals(1L,state()["workspaceVersion"])
        fail = true
        assertThrows(IllegalStateException::class.java) { record(receipt(2)) }
        fail = false
        assertEquals(1L,state()["workspaceVersion"])
        assertFalse(store.toString().contains("private-body"))
        assertTrue(state()["messages"].toString().contains("新建 · 笔记 #1"))
    }

    @Test fun failedCallAndNonUniqueOrDeletedSubjectsNeverBecomeAnImplicitTarget() {
        record(receipt())
        assertThrows(IllegalStateException::class.java) { protocol.proposal(proposal()) { _, _ -> error("transport") } }
        assertNull(protocol.proposal(proposal()) { _, _ -> result() }["previous"])
        record(receipt()+("action" to "delete"))
        assertNull(protocol.proposal(proposal()) { _, _ -> result() }["previous"])
        record(receipt()+mapOf("entity" to "task", "action" to "link", "ids" to listOf(8,9)))
        assertNull(protocol.proposal(proposal()) { _, _ -> result() }["previous"])
    }

    @Test fun switchingClearingAndNormalTurnsCannotRestoreAStaleReference() {
        fun chat(text:String) { assistant.request("assistant_preview",mapOf("text" to text)) }
        record(receipt())
        val old=receipt()
        chat("新对话 项目")
        assertEquals("项目",state()["current"])
        assertThrows(IllegalArgumentException::class.java) { record(old) }
        chat("切换对话 默认")
        assertThrows(IllegalArgumentException::class.java) { record(old) }
        assertNull(protocol.proposal(proposal()) { _,_ -> result() }["previous"])
        record(receipt(7))
        chat("查看记忆")
        assertNull(protocol.proposal(proposal()) { _,_ -> result() }["previous"])
        chat("清空当前对话")
        assertEquals(emptyList<Any>(),state()["messages"])
        chat("确认清空全部记忆")
        assertEquals("默认",state()["current"])
        assertThrows(IllegalArgumentException::class.java) { record(old) }
    }

    @Test fun requestSupersededByNewReceiptOrProposalIsDiscarded() {
        assertThrows(IllegalArgumentException::class.java) {
            protocol.proposal(proposal()) { _, _ -> record(receipt()); result() }
        }
        assertThrows(IllegalStateException::class.java) {
            protocol.proposal(proposal()) { _, _ ->
                WorkspaceProtocol(prefs).proposal(proposal()) { _, _ -> result() }
                result()
            }
        }
        val chat = protocol.beginChat()
        record(receipt(3))
        assertThrows(IllegalStateException::class.java) { protocol.finishChat(chat) }
        assertTrue(state()["messages"].toString().contains("#3"))
    }

    @Test fun blockedOrdinaryTurnInvalidatesThePreviousReference() {
        record(receipt())
        val response = assistant.request("assistant_preview", mapOf("text" to "验证码 private-value"))
        assertTrue(response["notes"].toString().contains("未保存"))
        assertFalse(store.toString().contains("private-value"))
        assertNull(protocol.proposal(proposal()) { _, _ -> result() }["previous"])
    }

    @Test fun rejectTrailingArgumentsAndStructuralValues() {
        val duplicate = args().toString().replaceFirst("{", "{\"title\":\"false\",")
        for (bad in listOf(args().toString() + "{}", args().toString() + " extra", duplicate,
            args().toString() + "\u0000extra", args(), 7, JSONObject.NULL)) {
            val value = result()
            value.getJSONArray("tool_calls").getJSONObject(0).getJSONObject("function").put("arguments", bad)
            assertThrows(IllegalArgumentException::class.java) {
                protocol.proposal(proposal()) { _, _ -> value }
            }
        }
        assertEquals(emptyList<Any>(), state()["messages"])
    }

    @Test fun allEntityTypesUseTypedProposalsAndVerifiedOperationsWithoutContent() {
        for ((entity, actions) in mapOf(
            "note" to listOf("create", "edit", "append", "delete"),
            "project" to listOf("create", "edit", "delete"),
            "countdown" to listOf("create", "edit", "delete"),
            "task" to listOf("link", "unlink")
        )) {
            for (action in actions + listOf("read", "list", "search", "clarify")) {
                val fieldsIn = args().put("entity", entity).put("action", action)
                    .put("title", if (action == "create") "展评" else "")
                    .put("target", if (action in setOf("list", "clarify", "create")) "" else "#1")
                    .put("project", if (action in setOf("link", "unlink")) "#2" else "")
                    .put("detail", if (action == "append") "private-body" else "")
                    .put("date", if (entity == "countdown" && action in setOf("create", "edit")) "2027-01-01" else "")
                val response = protocol.proposal(proposal()) { _, _ -> result(fieldsIn) }
                val fields = response["proposal"] as Map<*, *>
                assertEquals(entity, fields["entity"])
                assertEquals(action, fields["action"])
                val version = state()["workspaceVersion"] as Long
                if (action in actions) {
                    val saved = record(receipt() + mapOf("entity" to entity, "action" to action))
                    assertEquals(version + 1, saved["version"])
                } else assertEquals(version, state()["workspaceVersion"])
            }
        }
        assertEquals(12L, state()["workspaceVersion"])
        assertFalse(store.toString().contains("private-body"))
        assertFalse(store.toString().contains("展评"))
        val ids = (1..20).toList()
        val multi = record(receipt() + mapOf("entity" to "task", "action" to "unlink", "ids" to ids))
        assertTrue(multi["receipt"].toString().contains("#19、#20"))
        assertNull(protocol.proposal(proposal()) { _, _ -> result() }["previous"])
    }
}
