package com.pace.pace

import org.json.JSONArray
import org.json.JSONObject
import java.security.MessageDigest
import java.util.UUID

/** Scoped, display-only projection. The existing preference transaction commits
 * the complete result or nothing. No preview handle or workspace tool is imported. */
internal class AssistantHistory(private val data: JSONObject) {
    private val threads = data.child("threads")
    private val facts = data.child("facts")
    private val keys = data.child("displayKeys")
    private val versions = data.child("displayVersions")
    private val turns = mutableMapOf<String, Pair<String, JSONObject>>()
    private val pending = mutableListOf<String>()
    private val names = keys.keys().asSequence().associateBy { keys.getString(it) }.toMutableMap()

    private fun snapshot(): Map<String, Any?> {
        val rows = linkedMapOf<String, Any>()
        val base = mutableMapOf<String, Any>()
        for (id in versions.keys()) {
            val record = versions.getJSONObject(id)
            base[id] = record.keys().asSequence().associateWith { record.get(it) }
        }
        for (thread in threads.keys()) {
            val messages = threads.getJSONArray(thread)
            for (i in 1 until messages.length()) {
                val message = messages.getJSONObject(i)
                val id = message.opt("displayId") as? String ?: continue
                val user = messages.getJSONObject(i - 1)
                require(message.getString("role") == "assistant" && user.getString("role") == "user")
                turns[id] = thread to message
                val workspace = message.optJSONObject("workspace_write")
                if (workspace != null) {
                    // Original workspace text contains local record numbers.
                    // Only a typed aggregate is sent to other devices.
                    rows[id] = mapOf("kind" to TURN, "thread_name" to thread,
                        "user" to "工作区操作", "assistant" to "工作区回执",
                        "workspace_write" to mapOf("entity" to workspace.getString("entity"),
                            "action" to workspace.getString("action"), "count" to workspace.getInt("count")))
                    continue
                }
                val row = mutableMapOf<String, Any>("kind" to TURN, "thread_name" to thread,
                    "user" to user.getString("text"), "assistant" to message.getString("text"))
                val receipt = message.optJSONObject("calendar_write")
                if (receipt != null) {
                    val state = receipt.getString("state")
                    val total = receipt.getInt("editable_count")
                    if (state in setOf("saving", "unknown") || (state == "not_written" && total > 0)) {
                        pending.add(id)
                        continue
                    }
                    row["calendar_write"] = mapOf("state" to state, "editable_count" to total,
                        "count" to receipt.getInt("count"))
                }
                rows[id] = row
            }
        }
        val reserved = mutableListOf<String>()
        for (key in facts.keys()) {
            val id = keys.opt(key) as? String
            if (id == null) reserved.add(key)
            else rows[id] = mapOf("kind" to MEMORY, "key" to key, "value" to facts.getString(key))
        }
        // The stamp stays within the app. Compare again under the scope lock
        // to reject an export predating any local edits or model responses.
        val stamp = MessageDigest.getInstance("SHA-256").digest(data.toString().toByteArray())
            .joinToString("") { (it.toInt() and 255).toString(16).padStart(2, '0') }
        return mapOf("rows" to rows, "base" to base, "reserved" to reserved,
            "pending" to pending, "stamp" to stamp)
    }

    fun exchange(body: Map<String, Any?>): Map<String, Any?> {
        val before = snapshot()
        if (body.isEmpty()) return before
        require(body.keys == setOf("stamp", "changes") && body["changes"] is List<*>)
        if (body["stamp"] != before["stamp"]) return mapOf("applied" to false)
        val seen = mutableSetOf<String>()
        for (raw in body["changes"] as List<*>) {
            require(raw is Map<*, *> && (raw.keys == setOf("id", "base") || raw.keys == setOf("id", "base", "row")))
            val id = raw["id"] as String
            val uuid = UUID.fromString(id)
            require(uuid.version() == 4 && uuid.variant() == 2 && uuid.toString() == id && seen.add(id) && id !in pending)
            val base = raw["base"]
            if (base == null) {
                delete(id)
                versions.remove(id)
                continue
            }
            val fields = setOf("kind", "version", "digest")
            require(base is Map<*, *> && (base.keys == fields || base.keys == fields + setOf("thread_id", "position")))
            val kind = base["kind"]
            require(kind in setOf(TURN, MEMORY) && integer(base["version"]) in 0..9007199254740991L)
            require(Regex("[0-9a-f]{64}").matches(base["digest"] as String))
            if (base.containsKey("position")) {
                require(kind == TURN && integer(base["version"]) > 0)
                val thread = UUID.fromString(base["thread_id"] as String)
                require(thread.version() == 4 && thread.variant() == 2 && thread.toString() == base["thread_id"])
                require(integer(base["position"]) in 1..9007199254740991L)
            }
            require(if (kind == TURN) id !in names else id !in turns)
            if (raw.containsKey("row")) {
                val row = raw["row"]
                require(row is Map<*, *> && row["kind"] == kind)
                if (kind == TURN) writeTurn(id, row) else writeMemory(id, row)
            } else {
                require(id in names || id in turns)
            }
            versions.put(id, JSONObject(base))
        }
        return mapOf("applied" to true)
    }

    private fun index(pair: Pair<String, JSONObject>): Int {
        val list = threads.getJSONArray(pair.first)
        return (1 until list.length()).first { list.getJSONObject(it) === pair.second }
    }

    private fun delete(id: String) {
        turns[id]?.let { pair ->
            val list = threads.getJSONArray(pair.first)
            val i = index(pair)
            list.remove(i)
            list.remove(i - 1)
        }
        names[id]?.let { key ->
            redact(data, facts.getString(key), "[已移除]")
            facts.remove(key)
            keys.remove(key)
        }
    }

    private fun writeMemory(id: String, row: Map<*, *>) {
        require(row.keys == setOf("kind", "key", "value"))
        val key = text(row["key"], 200)
        require(if (names.containsKey(id)) names[id] == key else !facts.has(key))
        remember(data, key, text(row["value"], 4000), id)
    }

    private fun writeTurn(id: String, row: Map<*, *>) {
        val fields = setOf("kind", "thread_name", "user", "assistant")
        require(row.keys == fields || row.keys == fields + "calendar_write" || row.keys == fields + "workspace_write")
        val thread = text(row["thread_name"], 200)
        val user = JSONObject().put("role", "user").put("text", text(row["user"])).put("synced", true)
        val answer = text(row["assistant"])
        require("待确认的预览，未核实写入：" !in answer)
        val msg = JSONObject().put("role", "assistant").put("text", answer)
            .put("synced", true).put("displayId", id)
        if (row.containsKey("calendar_write")) {
            val receipt = row["calendar_write"]
            require(receipt is Map<*, *> && receipt.keys == setOf("state", "count", "editable_count"))
            val count = integer(receipt["count"])
            val total = integer(receipt["editable_count"])
            require(total in 0..Int.MAX_VALUE.toLong() && count in 0..total)
            require(if (receipt["state"] == "not_written") total == 0L
                else receipt["state"] in setOf("saved", "failed") && count > 0)
            msg.put("calendar_write", JSONObject(receipt))
        }
        if (row.containsKey("workspace_write")) {
            val proof = row["workspace_write"]
            require(proof is Map<*, *> && user.getString("text") == "工作区操作" && answer == "工作区回执")
            val (label, result) = WorkspaceProtocol.displayReceipt(proof)
            user.put("text", label).put("workspace", true)
            msg.put("text", result).put("workspace", true).put("workspace_write", JSONObject(proof))
        }
        val list = threads.optJSONArray(thread) ?: JSONArray().also { threads.put(thread, it) }
        val old = turns[id]
        if (old == null) list.put(user).put(msg)
        else {
            require(old.first == thread)
            require(!old.second.optBoolean("workspace") || old.second.optBoolean("synced"))
            val i = index(old)
            list.put(i - 1, user).put(i, msg)
        }
    }

    companion object {
        private data class Slot(val position: Long, val id: String, val answer: Int)

        // Sort whole pairs for display before taking the last 40 messages.
        // Do not touch the model's local chronology or any pending handles.
        fun displayOrder(data: JSONObject, entries: JSONArray): IntArray {
            val order = IntArray(entries.length()) { it }
            val versions = data.optJSONObject("displayVersions") ?: return order
            val groups = mutableMapOf<String, MutableList<Slot>>()
            for (i in 1 until entries.length()) {
                val id = entries.getJSONObject(i).opt("displayId") as? String ?: continue
                val meta = versions.optJSONObject(id) ?: continue
                if (!meta.has("position")) continue
                groups.getOrPut(meta.getString("thread_id")) { mutableListOf() }
                    .add(Slot(meta.getLong("position"), id, i))
            }
            for (group in groups.values) {
                val sorted = group.sortedWith(compareBy<Slot> { it.position }.thenBy { it.id })
                group.forEachIndexed { index, slot ->
                    order[slot.answer] = sorted[index].answer
                    order[slot.answer - 1] = sorted[index].answer - 1
                }
            }
            return order
        }

        private const val TURN = "assistant_turn"
        private const val MEMORY = "memory"
        private fun JSONObject.child(key: String) = optJSONObject(key) ?: JSONObject().also { put(key, it) }
        private fun integer(value: Any?): Long {
            require(value is Int || value is Long)
            return (value as Number).toLong()
        }
        private fun text(raw: Any?, limit: Int = 20000): String {
            require(raw is String && raw.isNotBlank() && raw.codePointCount(0, raw.length) <= limit)
            return raw.trim()
        }

        fun remember(data: JSONObject, key: String, value: String, id: String? = null) {
            val facts = data.child("facts")
            val old = facts.optString(key)
            if (old.isNotEmpty() && old != value) redact(data, old, "[已更正]")
            val keys = data.child("displayKeys")
            if (!keys.has(key)) keys.put(key, id ?: UUID.randomUUID().toString())
            facts.put(key, value)
        }

        private fun redact(data: JSONObject, old: String, replacement: String) {
            if (old.isEmpty()) return
            val all = data.child("threads")
            for (thread in all.keys()) {
                val list = all.getJSONArray(thread)
                for (i in 0 until list.length()) {
                    val row = list.getJSONObject(i)
                    row.put("text", row.getString("text").replace(old, replacement))
                }
            }
        }
    }
}
