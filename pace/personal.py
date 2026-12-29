"""Conversation and personal memory for one privately paired PACE service."""
import json
import time
import re
import secrets

from pace.local_assistant import LocalAssistant


def reply(message):
    return dict(notes=message, rows=[], editable=[], conflicts=[], range=None)


SECRET = re.compile(r"密码|密钥|验证码|配对码|私钥|api[ _-]?key|bearer\s|sk-[\w-]{12,}|password|token\s*[:=]", re.I)
PROFILE = (
    ("昵称", r"(?:以后)?(?:请)?叫我|我叫|我的昵称是"),
    ("组别", r"我(?:是|在|属于)|我的组别是"),
    ("身份", r"我的身份是|我的职业是"),
    ("偏好", r"我(?:通常|平时)?(?:更喜欢|喜欢|偏好|习惯)"),
)


def fact(text):
    explicit = re.fullmatch(r"(?:请)?(?:帮我)?(?:记住|记一下|记得)[ ：:，,]*(.+)", text)
    source = explicit[1] if explicit else text
    if explicit:
        pair = re.fullmatch(r"([^=：:]{1,40})[=：:](.{1,500})", source)
        if pair:
            return pair[1].strip(), pair[2].strip()
    for key, pattern in PROFILE:
        value = r"第?[一二三四五六七八九十百零\d]+组" if key == "组别" else r"[^，,。！？?!；;]{1,60}"
        match = re.fullmatch("(?:" + pattern + ")(" + value + ")", source)
        if match and not re.search(r"提醒我|帮我|请你|安排一下|你觉得|怎么办", match[1]):
            return key, match[1].strip()
    if explicit:
        pair = re.fullmatch(r"(?:我的)?(.{2,20}?)(?:是|改为|改成)(.{1,180})", source)
        if pair:
            return pair[1], pair[2]
        if len(source) <= 200:
            return "偏好·" + secrets.token_hex(3), source


def local_action(store, text, thread, *, allow_automatic_memory=True):
    command = text.strip().rstrip("。！？?!")
    if SECRET.search(text):
        return "请移除密码、密钥或验证码后再发送。这条消息未保存，也没有发送给模型。"
    if command in ("记忆帮助", "助手帮助"):
        return "可以直接聊天。试试「记住 会议偏好=下午」「查看记忆」「忘记 会议偏好」「新对话 课程」「切换对话 课程」「查看对话」「回顾 答辩」「清空当前对话」。"
    if command in ("查看记忆", "你记住了什么", "你记得我什么", "我的长期记忆"):
        return "\n".join(f"{k}：{v}" for k, v in store.facts().items()) or "还没有长期记忆。"
    if command == "清空全部记忆":
        return "这会删除所有对话和长期记忆。若确定，请输入「确认清空全部记忆」。"
    if command == "确认清空全部记忆":
        store.clear()
        return "已清空所有对话和长期记忆。"
    if command == "清空当前对话":
        store.clear_thread(thread)
        return "已清空当前对话，长期记忆仍保留。"
    if command in ("查看对话", "对话列表"):
        return "当前对话：" + thread + "\n" + "、".join(store.threads())
    match = re.fullmatch(r"(新对话|新建对话|切换对话|继续对话)(?:[ ：:]+(.{1,60}))?", command)
    if match:
        new = match[1].startswith("新")
        name = match[2] or ("对话-" + secrets.token_hex(4) if new else "")
        exists = name in store.threads()
        if new and exists:
            return "同名对话已存在，可以输入「切换对话 " + name + "」。"
        if not new and not exists:
            return "未找到该对话，请输入「查看对话」。"
        store.select_thread(name)
        return ("已新建对话：" if new else "已切换对话：") + name
    match = re.fullmatch(r"回顾[ ：:]+(.{1,60})", command)
    if match:
        return "\n".join(f"【{name}】{u[:250]}\n{a[:300]}" for name,u,a in store.search(match[1])) or "没有找到相关对话。"
    match = re.fullmatch(r"(?:请)?忘记[ ：:]*(?:我的)?(.{1,100})", command)
    if match:
        return "已忘记这条记忆。" if store.forget(match[1]) else "没有找到这个记忆名称，请输入「查看记忆」。"
    if allow_automatic_memory and not text.endswith(("?", "？")):
        item = fact(command)
        if item and all(item):
            store.remember(*item)
            return f"已记住{item[0]}：{item[1]}。可用「忘记 {item[0]}」移除。"
    if command.startswith(("记住", "请记住", "帮我记住")):
        return "请一次保存一项，例如「记住 会议偏好=下午」。"
    return None


def respond(store, payload, continuation_sink=None):
    text = payload["text"].strip()
    if not text or len(text) > 20000:
        raise ValueError("输入为空或过长")
    thread = store.active_thread()
    local = local_action(store, text, thread, allow_automatic_memory="workspace" not in payload)
    if local is not None:
        return reply(local)
    # Local notebook IDs are not calendar references. They are shared with
    # the workspace tool only through its separate, explicit opt-in.
    turns = store.history(thread, 10, include_workspace=False)
    history = [{k: v[:600] for k,v in turn.items()} for turn in turns]
    facts = store.facts(text[:1000], limit=8)
    # The paired service owns history. Legacy client fields may refer to a different thread.
    assistant = LocalAssistant(dict(events=payload["events"], text=text,
                                    **({"workspace": payload["workspace"], "workspace_mutations": payload.get("workspace_mutations"), "workspace_note_read": payload.get("workspace_note_read")} if "workspace" in payload else {})))
    result = assistant.preview(text, payload["group"].strip() or facts.get("组别", ""),
                               conversation=dict(history=history, facts=facts))
    notes = result.get("notes") or ""
    if not result["rows"] and "待确认的预览，未核实写入：" in notes:
        # A model may echo the history marker instead of calling the tools.
        notes = result["notes"] = "助手没有生成可确认的操作，日历未变更，请重试。"
    if result.get("rows"):
        draft = [dict(delete=r["before"]) if r["kind"] == "delete" else r["after"]
                 for r in result["rows"][:5]]
        notes += "\n待确认的预览，未核实写入：" + json.dumps(draft, ensure_ascii=False)[:1400]
    if not notes.strip():
        notes = "没有需要变更的事项。"
        result["notes"] = notes
    # The chooser's stable ID is an internal selector, not a user's words
    # or an authorization token. Keep natural text in private viewing history.
    display_text = (re.sub(r"\n〔参考资料：笔记 #[1-9]\d*〕$", "\n（已选择参考笔记）", text)
                    if payload.get("workspace_note_read") is True and "workspace" in payload else text)
    result["calendar_turn"] = store.append(thread, display_text, notes[:20000],
                                           calendar_edits=len(result["editable"]), private_context="workspace" in payload)
    pending = getattr(assistant, "workspace_resume", None)
    if pending is not None and continuation_sink is not None:
        result["workspace_token"] = continuation_sink(pending, thread, store.workspace_context(thread)[0])
        if pending.get("kind") == "note":
            result["note_budget_ms"] = max(0, int((pending["deadline"]-time.monotonic())*1000))
    result["range"] = assistant.last_range
    return result
