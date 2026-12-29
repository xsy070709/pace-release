"""Local assistant provider configuration and Windows credential storage."""
import base64
import ctypes
from ctypes import wintypes
import json
import os
from pathlib import Path
from urllib.parse import urlsplit
from urllib.request import Request, build_opener
from urllib.error import HTTPError

from pace.assistant import NoRedirect, api_key, parse_model_message, tool_required, record_model_usage
from pace.anthropic_messages import PROTOCOL as ANTHROPIC, VERSION as ANTHROPIC_VERSION, messages_payload, messages_response

PARATERA_BASE = "https://llmapi.paratera.com/v1"
PARATERA_MODEL = "DeepSeek-V4.1-Flash"


class _Blob(ctypes.Structure):
    _fields_ = [("size", wintypes.DWORD), ("data", ctypes.POINTER(ctypes.c_byte))]


def _dpapi(value, decrypt=False):
    if os.name != "nt":
        raise RuntimeError("自定义密钥需要 Windows 安全存储。")
    raw = ctypes.create_string_buffer(value)
    source = _Blob(len(value), ctypes.cast(raw, ctypes.POINTER(ctypes.c_byte)))
    target = _Blob()
    crypt = ctypes.windll.crypt32
    if decrypt:
        ok = crypt.CryptUnprotectData(ctypes.byref(source), None, None, None, None, 1, ctypes.byref(target))
    else:
        ok = crypt.CryptProtectData(ctypes.byref(source), None, None, None, None, 1, ctypes.byref(target))
    if not ok:
        raise RuntimeError("Windows 无法访问保存的密钥。")
    try:
        return ctypes.string_at(target.data, target.size)
    finally:
        local_free = ctypes.windll.kernel32.LocalFree
        local_free.argtypes = [wintypes.HLOCAL]
        local_free.restype = wintypes.HLOCAL
        local_free(ctypes.cast(target.data, wintypes.HLOCAL))


def _validate_base(base, protocol=None):
    parts = urlsplit(base)
    if parts.username or parts.password or parts.query or parts.fragment or not parts.hostname:
        raise ValueError("API 地址无效。")
    if parts.scheme != "https" and not (parts.scheme == "http" and parts.hostname in ("localhost", "127.0.0.1", "::1")):
        raise ValueError("API 地址须使用 HTTPS，本机地址可使用 HTTP。")
    try:
        parts.port
    except ValueError:
        raise ValueError("API 地址端口无效。") from None
    base = base.rstrip("/").removesuffix("/chat/completions").removesuffix("/responses")
    if protocol == ANTHROPIC:
        path = urlsplit(base).path
        if path.endswith("/messages") and path != "/messages":
            return base.removesuffix("/messages")
        if not path:
            return base + "/v1"
    return base


class Provider:
    def __init__(self, folder):
        self.path = Path(folder) / "provider.json"
        if self.path.exists():
            self.config = json.loads(self.path.read_text(encoding="utf-8"))
        else:
            try:
                api_key()
                default = "paratera"
            except RuntimeError:
                default = "chatgpt"
            self.config = {"provider": default, "baseUrl": "", "model": "", "secret": ""}

    def get(self, *, check_subscription=True):
        from pace import codex_provider
        c = self.config
        try:
            paratera_ready = bool(api_key())
        except RuntimeError:
            paratera_ready = False
        return {"provider": c["provider"], "baseUrl": c.get("baseUrl", ""),
                "model": c.get("model", ""), "hasKey": bool(c.get("secret")),
                "protocol": c.get("protocol", "chat_completions"),
                "promptCache": c.get("promptCache", False) is True,
                "chatgpt": codex_provider.status(timeout=5) if check_subscription else "unknown", "parateraReady": paratera_ready}

    def set(self, *, provider, baseUrl, model, apiKey, protocol=None, promptCache=None):
        if provider not in ("chatgpt", "custom", "paratera"):
            raise ValueError("请选择有效的模型服务。")
        if any(not isinstance(v, str) for v in (baseUrl, model, apiKey)):
            raise ValueError("模型配置无效。")
        if len(baseUrl) > 2048 or len(model) > 200 or len(apiKey) > 8192:
            raise ValueError("模型配置过长。")
        baseUrl, model, apiKey = baseUrl.strip(), model.strip(), apiKey.strip()
        if promptCache is not None and type(promptCache) is not bool:
            raise ValueError("提示缓存配置无效。")
        if provider == "custom":
            protocol = protocol if protocol is not None else self.config.get("protocol", "chat_completions")
            if protocol not in ("chat_completions", "responses", ANTHROPIC):
                raise ValueError("请选择支持的 API 协议。")
            baseUrl = _validate_base(baseUrl, protocol)
            # Cache use is opt-in and local to the configured service. Never
            # carry it silently to a different endpoint.
            promptCache = (protocol == ANTHROPIC and (promptCache is True or
                (promptCache is None and self.config.get("protocol") == ANTHROPIC
                 and self.config.get("baseUrl") == baseUrl
                 and self.config.get("promptCache") is True)))
            if not model:
                raise ValueError("请输入模型名称。")
            secret = self.config.get("secret", "") if self.config.get("baseUrl") == baseUrl else ""
            if apiKey:
                secret = base64.b64encode(_dpapi(apiKey.encode())).decode("ascii")
        else:
            promptCache = self.config.get("promptCache", False) is True
            protocol = self.config.get("protocol", "chat_completions")
            baseUrl = self.config.get("baseUrl", "")
            model = self.config.get("model", "")
            secret = self.config.get("secret", "")
        self.path.parent.mkdir(parents=True, exist_ok=True)
        config = {"provider": provider, "baseUrl": baseUrl, "model": model, "secret": secret, "protocol": protocol, "promptCache": promptCache}
        temp = self.path.with_suffix(".tmp")
        temp.write_text(json.dumps(config, ensure_ascii=False), encoding="utf-8")
        temp.replace(self.path)
        self.config = config
        return self.get(check_subscription=provider == "chatgpt")

    def call(self, messages, name, description, properties, *, allow_reply=False):
        config = self.config
        if config["provider"] == "chatgpt":
            from pace import codex_provider
            return codex_provider.call(messages, name, description, properties, allow_reply=allow_reply)
        if config["provider"] == "paratera":
            base, model, key = PARATERA_BASE, PARATERA_MODEL, api_key()
        else:
            base, model = _validate_base(config["baseUrl"], config.get("protocol")), config["model"]
            if not config.get("secret"):
                if urlsplit(base).hostname not in ("localhost", "127.0.0.1", "::1"):
                    raise RuntimeError("请先在模型设置中填写 API 密钥。")
                key = ""
            else:
                key = _dpapi(base64.b64decode(config["secret"]), decrypt=True).decode()
        schema = dict(type="object", properties=properties, required=tool_required(properties))
        function = dict(name=name, description=description, parameters=schema)
        responses = config["provider"] == "custom" and config.get("protocol") == "responses"
        anthropic = config["provider"] == "custom" and config.get("protocol") == ANTHROPIC
        if anthropic:
            payload = messages_payload(messages, name, description, schema, model, allow_reply,
                                       cache=config.get("promptCache") is True)
        elif responses:
            payload = dict(model=model, input=response_input(messages), store=False,
                           max_output_tokens=3000, include=["reasoning.encrypted_content"],
                           tools=[dict(type="function", **function, strict=False)],
                           tool_choice="auto" if allow_reply else "required")
        else:
            payload = dict(model=model, messages=messages, temperature=0, max_tokens=3000,
                           tools=[dict(type="function", function=function)],
                           tool_choice="auto" if allow_reply else "required")
            if config["provider"] == "paratera":
                payload["thinking"] = {"type": "disabled"}
        headers = {"Content-Type": "application/json"}
        if anthropic:
            headers["anthropic-version"] = ANTHROPIC_VERSION
            if key:
                headers["x-api-key"] = key
        elif key:
            headers["Authorization"] = "Bearer " + key
        endpoint = (base if urlsplit(base).path.endswith("/messages") else base + "/messages") if anthropic else (
            base + ("/responses" if responses else "/chat/completions"))
        request = Request(endpoint,
                          data=json.dumps(payload, ensure_ascii=False).encode(), headers=headers)
        try:
            with build_opener(NoRedirect).open(request, timeout=60) as response:
                body = response.read(8 * 1024 * 1024 + 1)
                if len(body) > 8 * 1024 * 1024:
                    raise RuntimeError("模型响应过长，请缩小范围后重试。")
                raw = json.loads(body)
                record_model_usage(raw.get("usage"), anthropic=anthropic)
                message = (messages_response(raw) if anthropic else
                           response_message(raw) if responses else raw["choices"][0]["message"])
            return parse_model_message(messages, message, name, properties, allow_reply)
        except HTTPError as exc:
            raise RuntimeError(f"模型服务请求失败（HTTP {exc.code}）。") from None
        except OSError:
            raise RuntimeError("无法连接模型服务，请检查网络和配置。") from None
        except (KeyError, IndexError, TypeError, ValueError):
            raise ValueError("模型未返回有效的工具调用，请重新核对。") from None



def response_input(messages):
    items = []
    for msg in messages:
        if "_response_output" in msg:
            items.extend(msg["_response_output"])
        elif msg.get("tool_calls"):
            for call in msg["tool_calls"]:
                items.append(dict(type="function_call", call_id=call["id"], **call["function"]))
        elif msg["role"] == "tool":
            items.append(dict(type="function_call_output", call_id=msg["tool_call_id"], output=msg["content"]))
        else:
            items.append(dict(role=msg["role"], content=msg["content"]))
    return items


def response_message(raw):
    if raw.get("status") != "completed" or not isinstance(raw.get("output"), list):
        raise ValueError("模型未完成响应，请重试。")
    calls, text, continuation = [], [], []
    for item in raw["output"]:
        kind = item.get("type")
        if kind == "function_call":
            call_id, name, args = item.get("call_id"), item.get("name"), item.get("arguments")
            if not all(isinstance(v, str) and v for v in (call_id, name, args)):
                raise ValueError("模型返回了无效工具调用。")
            calls.append(dict(id=call_id, type="function", function=dict(name=name, arguments=args)))
            continuation.append(item)
        elif kind == "reasoning":
            # Opaque provider item required for stateless continuation.
            continuation.append(item)
        elif kind == "message":
            for part in item.get("content", []):
                if part.get("type") == "output_text" and isinstance(part.get("text"), str):
                    text.append(part["text"])
            continuation.append(item)
    result = dict(content="".join(text))
    if calls:
        result.update(tool_calls=calls, _response_output=continuation)
    return result
