package com.pace.pace

import org.json.JSONArray
import org.json.JSONObject
import org.json.JSONException
import java.net.URL

/** Native Messages encoding for the same client-only, read/preview harness.
 * Provider continuation stays in memory for this turn and is never rendered. */
internal object AnthropicMessages {
    const val PROTOCOL = "anthropic_messages"
    const val VERSION = "2023-06-01"
    const val INCOMPLETE = "模型未完整返回结果，请缩小需求或检查模型设置。"

    fun endpoint(base: String): String {
        val path = URL(base).path
        return when {
            path.endsWith("/messages") -> base
            path.isEmpty() || path == "/" -> base.trimEnd('/') + "/v1/messages"
            else -> base.trimEnd('/') + "/messages"
        }
    }

    fun payload(
        messages: JSONArray, tool: JSONObject, required: Boolean,
        model: String, cache: Boolean
    ): JSONObject {
        val system = JSONArray()
        val turns = mutableListOf<JSONObject>()

        fun append(role: String, blocks: JSONArray) {
            if (blocks.length() == 0 || (turns.isEmpty() && role == "assistant")) return
            val last = turns.lastOrNull()
            if (last?.optString("role") == role) {
                val content = last.getJSONArray("content")
                if (role == "user" && (0 until blocks.length()).any { blocks.getJSONObject(it).optString("type") == "tool_result" }) {
                    require((0 until content.length()).all { content.getJSONObject(it).optString("type") == "tool_result" }) {
                        "工具结果顺序无效。"
                    }
                }
                for (i in 0 until blocks.length()) content.put(blocks.getJSONObject(i))
            } else turns.add(JSONObject().put("role", role).put("content", blocks))
        }

        for (i in 0 until messages.length()) {
            val message = messages.getJSONObject(i)
            val role = message.optString("role")
            val text = message.optString("content", "")
            val opaque = message.optJSONArray("_anthropic_content")
            val calls = message.optJSONArray("tool_calls")
            when {
                role == "system" -> {
                    if (text.isNotEmpty()) system.put(JSONObject().put("type", "text").put("text", text))
                }
                opaque != null -> append("assistant", JSONArray(opaque.toString()))
                calls != null -> {
                    val blocks = JSONArray()
                    if (text.isNotEmpty()) blocks.put(JSONObject().put("type", "text").put("text", text))
                    for (j in 0 until calls.length()) {
                        val call = calls.getJSONObject(j)
                        val fn = call.getJSONObject("function")
                        blocks.put(JSONObject().put("type", "tool_use").put("id", call.getString("id"))
                            .put("name", fn.getString("name")).put("input", JSONObject(fn.getString("arguments"))))
                    }
                    append("assistant", blocks)
                }
                role == "tool" -> {
                    val block = JSONObject().put("type", "tool_result")
                        .put("tool_use_id", message.getString("tool_call_id")).put("content", text)
                    val error = try { JSONObject(text) } catch (_: JSONException) { null }
                    if (error?.opt("ok") == false) block.put("is_error", true)
                    append("user", JSONArray().put(block))
                }
                role in listOf("user", "assistant") -> {
                    if (text.isNotEmpty()) append(role, JSONArray().put(JSONObject().put("type", "text").put("text", text)))
                }
                else -> throw IllegalArgumentException("助手对话角色无效。")
            }
        }
        require(turns.isNotEmpty() && turns.first().optString("role") == "user") { "缺少用户指令。" }
        if (cache) {
            // Explicit cache boundaries, compatible with gateways that do not
            // implement top-level automatic caching. Do not mutate originals.
            if (system.length() > 0) system.getJSONObject(system.length() - 1)
                .put("cache_control", JSONObject().put("type", "ephemeral"))
            val last = turns.last()
            val blocks = last.getJSONArray("content")
            val block = blocks.getJSONObject(blocks.length()-1)
            if (last.optString("role") == "user" && block.optString("type") in listOf("text", "tool_result"))
                block.put("cache_control", JSONObject().put("type", "ephemeral"))
        }
        val fn = tool.getJSONObject("function")
        val choice = JSONObject().put("type", if (required) "tool" else "auto").put("disable_parallel_tool_use", true)
        if (required) choice.put("name", fn.getString("name"))
        val result = JSONObject().put("model", model).put("max_tokens", 3000)
            .put("messages", JSONArray(turns)).put("tool_choice", choice)
            .put("tools", JSONArray().put(JSONObject().put("name", fn.getString("name"))
                .put("description", fn.getString("description")).put("input_schema", fn.getJSONObject("parameters"))))
        if (system.length() > 0) result.put("system", system)
        return result
    }

    fun response(raw: JSONObject): JSONObject {
        val reason = raw.optString("stop_reason")
        // The transport is complete-response only. Never turn max_tokens,
        // pause_turn etc. into an actionable partial proposal.
        check(reason in listOf("tool_use", "end_turn", "stop_sequence", "refusal")) { INCOMPLETE }
        val content = raw.optJSONArray("content") ?: throw IllegalArgumentException("模型返回的 Messages 内容无效。")
        val calls = JSONArray()
        val text = StringBuilder()
        for (i in 0 until content.length()) {
            val block = content.getJSONObject(i)
            when (block.optString("type")) {
                "tool_use" -> {
                    require(block.opt("id") is String && block.getString("id").isNotBlank() &&
                        block.opt("name") is String && block.getString("name").isNotBlank() &&
                        block.opt("input") is JSONObject) { "模型返回了无效工具调用。" }
                    calls.put(JSONObject().put("id", block.getString("id")).put("type", "function")
                        .put("function", JSONObject().put("name", block.getString("name"))
                            .put("arguments", block.getJSONObject("input").toString())))
                }
                "text" -> {
                    require(block.opt("text") is String) { "模型返回的 Messages 内容无效。" }
                    text.append(block.getString("text"))
                }
                "thinking", "redacted_thinking" -> Unit  // replay whole original block only with call
                else -> throw IllegalArgumentException("模型返回了不支持的内容块。")
            }
        }
        check((calls.length() > 0) == (reason == "tool_use")) { INCOMPLETE }
        return JSONObject().put("role", "assistant").put("content", text.toString()).put("_anthropic_mode", true).also {
            if (calls.length() > 0) it.put("tool_calls", calls).put("_anthropic_content", content)
        }
    }
}
