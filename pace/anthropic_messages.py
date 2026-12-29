"""Native Anthropic Messages transport for PACE's client-only tools.

Normalize to the app's existing in-turn tool-call contract without executing
or persisting provider thinking blocks. Only the selected custom endpoint is
used; no model credentials or personal data are included in exceptions.
"""
import copy
import json

PROTOCOL = "anthropic_messages"
VERSION = "2023-06-01"


def messages_payload(messages, name, description, schema, model, allow_reply, cache=False):
    system, turns = [], []

    def append(role, blocks):
        if not blocks:
            return
        # Anthropic combines adjacent equal roles; perform it explicitly so
        # consecutive tool results and any explanatory text form one user turn.
        if not turns and role == "assistant":
            return  # recent-history truncation may leave an orphan answer
        if turns and turns[-1]["role"] == role:
            if role == "user" and any(b["type"] == "tool_result" for b in blocks):
                if any(b["type"] != "tool_result" for b in turns[-1]["content"]):
                    raise ValueError("工具结果顺序无效。")
            turns[-1]["content"].extend(blocks)
        else:
            turns.append(dict(role=role, content=blocks))

    for message in messages:
        role = message.get("role")
        text = message.get("content")
        if role == "system":
            if isinstance(text, str) and text:
                system.append(dict(type="text", text=text))
        elif isinstance(message.get("_anthropic_content"), list):
            # Preserve signatures and original ordering in memory, never
            # publish them or alter them with caching annotations.
            append("assistant", copy.deepcopy(message["_anthropic_content"]))
        elif message.get("tool_calls"):
            blocks = [dict(type="text", text=text)] if isinstance(text, str) and text else []
            for call in message["tool_calls"]:
                fn = call["function"]
                blocks.append(dict(type="tool_use", id=call["id"], name=fn["name"],
                                   input=json.loads(fn["arguments"])))
            append("assistant", blocks)
        elif role == "tool":
            block = dict(type="tool_result", tool_use_id=message["tool_call_id"], content=text)
            try:
                error = json.loads(text)
            except (ValueError, TypeError):
                error = None
            if isinstance(error, dict) and error.get("ok") is False:
                block["is_error"] = True
            append("user", [block])
        elif role in ("user", "assistant"):
            if isinstance(text, str) and text:
                append(role, [dict(type="text", text=text)])
        else:
            raise ValueError("助手对话角色无效。")

    if not turns or turns[0]["role"] != "user":
        raise ValueError("缺少用户指令。")
    if cache:
        # Explicit stable prefix + moving last USER block. No top-level
        # automatic-caching feature assumption, and no mutation of originals.
        if system:
            system[-1]["cache_control"] = {"type": "ephemeral"}
        last = turns[-1]
        if last["role"] == "user" and last["content"][-1]["type"] in ("text", "tool_result"):
            last["content"][-1]["cache_control"] = {"type": "ephemeral"}
    choice = {"type": "auto" if allow_reply else "tool", "disable_parallel_tool_use": True}
    if not allow_reply:
        choice["name"] = name
    result = dict(model=model, max_tokens=3000, messages=turns,
                  tools=[dict(name=name, description=description, input_schema=schema)],
                  tool_choice=choice)
    if system:
        result["system"] = system
    return result


def messages_response(raw):
    reason = raw.get("stop_reason")
    # A truncated, paused or otherwise incomplete model output cannot be an
    # actionable proposal. Don't silently retry a potentially billable call.
    if reason not in ("tool_use", "end_turn", "stop_sequence", "refusal"):
        raise RuntimeError("模型未完整返回结果，请缩小需求或检查模型设置。")
    content = raw.get("content")
    if not isinstance(content, list):
        raise ValueError("模型返回的 Messages 内容无效。")
    calls, text = [], []
    for block in content:
        if not isinstance(block, dict):
            raise ValueError("模型返回的 Messages 内容无效。")
        kind = block.get("type")
        if kind == "tool_use":
            cid, name, args = block.get("id"), block.get("name"), block.get("input")
            if not all(isinstance(v, str) and v.strip() for v in (cid, name)) or not isinstance(args, dict):
                raise ValueError("模型返回了无效工具调用。")
            calls.append(dict(id=cid, type="function",
                              function=dict(name=name, arguments=json.dumps(args, ensure_ascii=False))))
        elif kind == "text":
            if not isinstance(block.get("text"), str):
                raise ValueError("模型返回的 Messages 内容无效。")
            text.append(block["text"])
        elif kind not in ("thinking", "redacted_thinking"):
            # PACE declares no server tools; never accept an unrecognized
            # provider tool/result as an application action.
            raise ValueError("模型返回了不支持的内容块。")
    if bool(calls) != (reason == "tool_use"):
        raise RuntimeError("模型未完整返回结果，请重新核对。")
    message = dict(content="".join(text), _anthropic_mode=True)
    if calls:
        message.update(tool_calls=calls, _anthropic_content=content)
    return message
