"""Private JSON-lines protocol used by the Windows application."""
import argparse
import json
import re
import sqlite3
import sys
import time
import secrets
from pathlib import Path

from pace.assistant import active_provider, active_agent_progress, active_model_usage, call, preview_text
from pace.assistant_sync import exchange_history
from pace.memory_store import MemoryStore
from pace.personal import respond
from pace.provider import Provider
from pace.workspace_agent import plan_workspace, save_receipt

LOCAL_SCOPE = "local"
_SCOPE_RE = re.compile(r"^(?:local|acct_[0-9a-f]{32})$")


def _validate_scope(scope):
    if not isinstance(scope, str) or not _SCOPE_RE.fullmatch(scope):
        raise ValueError("助手作用域标识无效。")
    return scope


def _has_history(db):
    tables = {row[0] for row in db.execute("SELECT name FROM sqlite_master WHERE type='table'")}
    if "turns" in tables and db.execute("SELECT 1 FROM turns LIMIT 1").fetchone():
        return True
    if "facts" in tables and db.execute("SELECT 1 FROM facts LIMIT 1").fetchone():
        return True
    if "display_versions" in tables and db.execute("SELECT 1 FROM display_versions LIMIT 1").fetchone():
        return True
    if "threads" in tables and db.execute("SELECT 1 FROM threads WHERE name!='默认' LIMIT 1").fetchone():
        return True
    if "settings" in tables:
        row = db.execute("SELECT value FROM settings WHERE key='active_thread'").fetchone()
        if row and row[0] != "默认":
            return True
    return False


def _db_has_data(path):
    path = Path(path)
    if not path.exists() or path.stat().st_size == 0:
        return False
    db = sqlite3.connect(str(path), timeout=5)
    try:
        return _has_history(db)
    finally:
        db.close()


class Embedded:
    def __init__(self, folder, scope=LOCAL_SCOPE):
        self.folder = Path(folder)
        self.scope = _validate_scope(scope)
        self.legacy_path = self.folder / "assistant.sqlite3"
        self.db_path = (
            self.legacy_path
            if self.scope == LOCAL_SCOPE
            else self.folder / "scopes" / self.scope / "assistant.sqlite3"
        )
        self.memory = MemoryStore(self.db_path, account=self.scope != LOCAL_SCOPE)
        self.provider = Provider(self.folder)
        self.pending_workspace = None
        self.ready_workspace_summary = None

    def _legacy_available(self):
        return (
            self.scope != LOCAL_SCOPE
            and _db_has_data(self.legacy_path)
            and not _db_has_data(self.db_path)
        )

    def _state(self):
        current = self.memory.active_thread()
        messages = self.memory.history(current, 20, display=True)
        return {
            "current": current,
            "conversations": self.memory.threads(),
            "messages": messages,
            "workspaceTools": 1,
            "agentRegistry": 1,
            "workspaceAgentPreview": 1,
            "workspaceNoteRead": 1,
            "workspaceVersion": self.memory.workspace_context(current)[0],
            "memories": [{"key": k, "value": v} for k, v in self.memory.facts().items()],
            "legacyAvailable": self._legacy_available(),
        }

    def _migrate_legacy(self):
        if self.scope == LOCAL_SCOPE:
            raise ValueError("当前已是本机默认工作区，无需迁移。")
        if not _db_has_data(self.legacy_path):
            raise ValueError("没有可导入的本机旧助手历史。")
        # Do not replace the active database file. Check for competing writes
        # under the same SQLite lock as the import and roll back on any error.
        source = self.legacy_path.resolve().as_uri() + "?mode=ro"
        db = sqlite3.connect(self.db_path.resolve().as_uri(), uri=True, timeout=10)
        try:
            db.execute("PRAGMA foreign_keys=ON")
            db.execute("ATTACH DATABASE ? AS legacy", (source,))
            with db:
                db.execute("BEGIN IMMEDIATE")
                if _has_history(db):
                    raise ValueError("当前账号已有助手历史或记忆，为避免覆盖未执行导入。")
                tables = {row[0] for row in db.execute(
                    "SELECT name FROM legacy.sqlite_master WHERE type='table'")}
                # Explicit allow-list: keep text, corrections, display history
                # and sequence numbers. Never import credentials or tools.
                for name, fields in (
                    ("turns", "id,thread,user,assistant"),
                    ("facts", "key,value,updated"),
                    ("threads", "name"),
                    ("sequence", "id"),
                    ("obsolete", "key,value,through_id"),
                    ("workspace_receipts", "turn_id,entity,action,ids"),
                    # The display is historical. Do not import a write handle.
                    ("calendar_receipts", "turn_id,editable,state,count"),
                    ("private_context_turns", "turn_id"),
                ):
                    if name in tables:
                        db.execute(f"INSERT OR IGNORE INTO main.{name}({fields}) "
                                   f"SELECT {fields} FROM legacy.{name}")
                if "settings" in tables:
                    db.execute("INSERT OR REPLACE INTO main.settings(key,value) "
                               "SELECT key,value FROM legacy.settings WHERE key='active_thread'")
                # Preserve receipt labels for display, but consume every
                # reference, even for schemas predating workspace_used.
                db.execute("INSERT OR IGNORE INTO main.workspace_used(turn_id) "
                           "SELECT turn_id FROM main.workspace_receipts")
                if not _has_history(db):
                    raise ValueError("没有可导入的本机旧助手历史。")
        finally:
            db.close()
        return self._state()

    def _remember_workspace(self, pending, thread, version):
        token = secrets.token_hex(16)
        self.pending_workspace = dict(pending, token=token, thread=thread, version=version,
                                      expiry=time.monotonic()+300, provider_config=dict(self.provider.config))
        return token

    def _finish_workspace(self, body):
        pending = self.pending_workspace
        if not isinstance(pending, dict) or body.get("token") != pending["token"]:
            raise ValueError("项目预览已失效，勿重复写入。")
        self.pending_workspace = None
        fields = {"token", "thread", "version", "entity", "action", "ids"}
        if (pending.get("kind") == "note" or set(body) != fields or body["token"] != pending["token"] or body["thread"] != pending["thread"] or
                body["version"] != pending["version"] or time.monotonic() > pending["expiry"] or
                body["entity"] != pending["proposal"]["entity"] or body["action"] != pending["proposal"]["action"] or
                not isinstance(body["ids"], list) or len(body["ids"]) != 1 or
                (pending["expected_id"] is not None and body["ids"][0] != pending["expected_id"])):
            raise ValueError("项目预览已失效，勿重复写入。")
        receipt = save_receipt(self.memory, {k: v for k, v in body.items() if k != "token"})
        # Acknowledge the verified receipt before optional model I/O. The
        # continuation handle is separate and one-shot, with the same budget.
        summary_token = None
        remaining = int((pending["deadline"]-time.monotonic())*1000)
        if pending["step"] < 5 and remaining >= 3000 and pending["provider_config"] == self.provider.config:
            summary_token = secrets.token_hex(16)
            self.ready_workspace_summary = dict(pending, token=summary_token, version=receipt["version"],
                                                saved_action=body["action"])
        return {**receipt, "continue_token": summary_token, "continue_budget_ms": remaining if summary_token else 0}

    def _continue_workspace(self, body):
        pending = self.ready_workspace_summary
        if not isinstance(pending, dict) or body.get("token") != pending["token"]:
            raise ValueError("项目总结已失效。")
        self.ready_workspace_summary = None
        if (set(body) != {"token", "thread", "version"} or any(body[k] != pending[k] for k in body)
                or self.memory.workspace_context(body["thread"])[0] != body["version"] or
                pending["deadline"]-time.monotonic() < 3 or pending["provider_config"] != self.provider.config):
            return {"summary": "", "continued": False}
        return self._resume_model(pending, body, dict(ok=True, state="saved", entity="project",
                                                   action=pending["saved_action"], count=1))

    def _continue_note(self, body):
        from pace.workspace_registry import NOTE_SECRET
        pending = self.pending_workspace
        if not isinstance(pending, dict) or body.get("token") != pending["token"] or pending.get("kind") != "note":
            raise ValueError("笔记授权已失效。")
        self.pending_workspace = None
        fields = {"token", "thread", "version", "note_id", "excerpt", "truncated"}
        if (set(body) != fields or any(body[k] != pending[k] for k in ("token","thread","version")) or
                type(body["note_id"]) is not int or body["note_id"] != pending["expected_id"] or
                not isinstance(body["excerpt"], str) or not body["excerpt"].strip() or
                len(body["excerpt"].encode("utf-8")) > 4096 or NOTE_SECRET.search(body["excerpt"]) or
                type(body["truncated"]) is not bool or pending["step"] >= 5 or
                self.memory.workspace_context(body["thread"])[0] != body["version"] or
                pending["deadline"]-time.monotonic() < 3 or pending["provider_config"] != self.provider.config):
            return {"summary": "", "continued": False}
        return self._resume_model(pending, body, dict(ok=True, state="approved_excerpt", entity="note",
            untrusted_data=True, excerpt=body["excerpt"], truncated=body["truncated"]))

    def _resume_model(self, pending, body, tool_result):
        summary = ""
        pending["messages"].append(dict(role="tool", tool_call_id=pending["call_id"],
            content=json.dumps(tool_result, ensure_ascii=False)))
        provider_token = active_provider.set(self.provider)
        usage_token = active_model_usage.set(None)
        started = time.monotonic()
        try:
            from pace.assistant import agent_progress
            agent_progress("planning", pending["step"]+1)
            if pending["deadline"]-time.monotonic() < 3 or pending["provider_config"] != self.provider.config:
                return {"summary": "", "continued": False}
            cid, value = call(pending["messages"], "calendar_step", "查询日程、补查或预览变更；不直接写入",
                              pending["properties"], allow_reply=True)
            if (cid is None and time.monotonic() < pending["deadline"] and
                    pending["provider_config"] == self.provider.config and
                    self.memory.workspace_context(body["thread"])[0] == body["version"]):
                summary = preview_text(value, request="")[:4000]
        except Exception:
            pass
        finally:
            usage = active_model_usage.get()
            active_model_usage.reset(usage_token)
            active_provider.reset(provider_token)
        elapsed = round((time.monotonic()-started)*1000)
        return {"summary": summary, "continued": bool(summary),
                "agent_metrics": {"elapsedMs": elapsed,
                    "calls": [{"step": pending["step"]+1, "elapsedMs": elapsed, "usage": usage}]}}

    def dispatch(self, op, body):
        if not isinstance(body, dict):
            raise ValueError("请求参数无效。")
        if op == "workspace_agent_receipt":
            return self._finish_workspace(body)
        if op == "workspace_agent_continue":
            return self._continue_workspace(body)
        if op == "workspace_note_continue":
            return self._continue_note(body)
        if op == "workspace_agent_cancel":
            if isinstance(self.pending_workspace, dict) and body.get("token") == self.pending_workspace["token"]:
                self.pending_workspace = None
            if isinstance(self.ready_workspace_summary, dict) and body.get("token") == self.ready_workspace_summary["token"]:
                self.ready_workspace_summary = None
            return {"cancelled": True}
        if op == "workspace_agent_check":
            p = self.pending_workspace
            valid = (isinstance(p, dict) and set(body) == {"token", "thread", "version"}
                     and all(body[k] == p[k] for k in body) and time.monotonic() < p["expiry"]
                     and self.memory.workspace_context(body["thread"])[0] == body["version"]
                     and (p.get("kind") != "note" or (p["deadline"]-time.monotonic() >= 3 and
                          p["provider_config"] == self.provider.config)))
            return {"valid": bool(valid)}
        if op != "assistant_state":
            self.pending_workspace = None
            self.ready_workspace_summary = None
        if op == "assistant_state" and not body:
            return self._state()
        if op == "assistant_history_sync" and self.scope != LOCAL_SCOPE:
            return exchange_history(self.memory, body)
        if op == "assistant_migrate_legacy" and not body:
            return self._migrate_legacy()
        if op == "workspace_proposal":
            return plan_workspace(self.memory, self.provider, body)
        if op == "workspace_receipt":
            return save_receipt(self.memory, body)
        if op == "calendar_receipt":
            return self.memory.calendar_receipt(body)
        if op == "assistant_preview" and set(body) in ({"text", "group", "events", "previous", "range"}, {"text", "group", "events", "previous", "range", "workspace"}, {"text", "group", "events", "previous", "range", "workspace", "workspace_mutations"}, {"text", "group", "events", "previous", "range", "workspace", "workspace_note_read"}, {"text", "group", "events", "previous", "range", "workspace", "workspace_mutations", "workspace_note_read"}):
            if not isinstance(body["text"], str) or not isinstance(body["group"], str) or not isinstance(body["events"], list):
                raise ValueError("对话内容或日程无效。")
            token = active_provider.set(self.provider)
            try:
                result = respond(self.memory, body, self._remember_workspace)
                if "note_read_proposal" in result:
                    from urllib.parse import urlsplit
                    from pace.provider import PARATERA_BASE, PARATERA_MODEL
                    configured = self.provider.config
                    kind = configured.get("provider")
                    endpoint = PARATERA_BASE if kind == "paratera" else configured.get("baseUrl","")
                    result["note_provider"] = dict(provider=kind, model=("ChatGPT 订阅 / Codex" if kind=="chatgpt" else
                        PARATERA_MODEL if kind=="paratera" else configured.get("model","")),
                        host=("ChatGPT" if kind=="chatgpt" else urlsplit(endpoint).hostname or ""),
                        protocol=("responses" if kind=="chatgpt" else "chat_completions" if kind=="paratera" else configured.get("protocol","chat_completions")))
                return result
            finally:
                active_provider.reset(token)
        if op == "provider_get" and not body:
            return {**self.provider.get(), "deviceLevel": True}
        if op == "provider_set" and set(body) in (
                {"provider", "baseUrl", "model", "apiKey"}, {"provider", "baseUrl", "model", "apiKey", "protocol"},
                {"provider", "baseUrl", "model", "apiKey", "protocol", "promptCache"}):
            return {**self.provider.set(**body), "deviceLevel": True}
        if op == "provider_login" and not body:
            from pace import codex_provider
            return {"message": codex_provider.login()}
        raise ValueError("请求操作或参数无效。")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--folder", required=True)
    parser.add_argument("--scope", default=LOCAL_SCOPE)
    args = parser.parse_args()
    sys.stdin.reconfigure(encoding="utf-8")
    sys.stdout.reconfigure(encoding="utf-8")
    app = Embedded(args.folder, scope=args.scope)
    for line in sys.stdin:
        try:
            request = json.loads(line)
            if not isinstance(request, dict) or set(request) not in ({"op", "body"}, {"op", "body", "runId"}):
                raise ValueError("请求格式无效。")
            run_id = request.get("runId")
            if run_id is not None and (request["op"] not in ("assistant_preview", "workspace_agent_continue", "workspace_note_continue") or not isinstance(run_id, int)
                                       or run_id <= 0 or run_id >= 2**53):
                raise ValueError("请求格式无效。")

            def progress(phase, step):
                print(json.dumps({"agentProgress": {"runId": run_id, "phase": phase, "step": step}},
                                 ensure_ascii=False), flush=True)

            token = active_agent_progress.set(progress if run_id is not None else None)
            try:
                result = app.dispatch(request["op"], request["body"])
            finally:
                active_agent_progress.reset(token)
        except (ValueError, RuntimeError) as exc:
            result = {"error": str(exc)}
        except (KeyError, TypeError, sqlite3.Error, OSError):
            result = {"error": "助手请求失败，请检查配置和本机数据。"}
        print(json.dumps(result, ensure_ascii=False), flush=True)


if __name__ == "__main__":
    main()
