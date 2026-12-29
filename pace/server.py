"""供 PACE 联调的最小 JSON 服务。联网演示仅使用虚构日程。"""

import hmac
import json
import re
import secrets
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pace.store import Conflict, dump


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, status, obj):
        data = dump(obj).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def handle_api(self):
        token = self.headers.get("Authorization", "").encode()
        if not hmac.compare_digest(token, ("Bearer " + self.server.pin).encode()):
            return self.reply(401, {"error": "配对码无效"})
        route = re.fullmatch(r"/v1/([AB])(?:/(preview|selection|commit))?", self.path)
        if not route:
            return self.reply(404, {"error": "没有此接口"})
        c, op = route.groups()
        db = self.server.store
        try:
            if self.command == "GET" and not op:
                return self.reply(200, db.get(c))
            if self.command != "POST" or not op:
                return self.reply(405, {"error": "请检查请求方式"})
            n = int(self.headers.get("Content-Length", "0"))
            if not 0 < n <= 65536 or self.headers.get_content_type() != "application/json":
                return self.reply(400, {"error": "请提交 64 KB 以内的 JSON"})
            obj = json.loads(self.rfile.read(n).decode())
            if not isinstance(obj, dict):
                raise ValueError("请使用 JSON 对象")
            if op == "preview":
                if set(obj) != {"notice", "role", "revision"}:
                    raise ValueError("核对只接受原文、组别和版本")
                result = db.propose(c, obj["notice"], obj["role"], obj["revision"])
            else:
                if set(obj) != {"ticket", "ids"}:
                    raise ValueError("仅接受预览票据和选中的条目编号")
                action = db.selection if op == "selection" else db.apply
                result = action(c, obj["ticket"], obj["ids"])
            return self.reply(200, result)
        except Conflict as exc:
            return self.reply(409, {"error": str(exc)})
        except (ValueError, KeyError, UnicodeError, TypeError, RecursionError):
            return self.reply(400, {"error": "参数或输入有误，请检查文本、日历和选项"})
        except Exception:
            return self.reply(500, {"error": "未能确认保存状态，请重新读取日历"})

    do_GET = handle_api
    do_POST = handle_api


def start(store, lan=False, port=0):
    httpd = ThreadingHTTPServer(("0.0.0.0" if lan else "127.0.0.1", port), Handler)
    httpd.pin = secrets.token_hex(6)
    httpd.store = store
    threading.Thread(target=httpd.serve_forever, kwargs={"poll_interval": 0.1}, daemon=True).start()
    return httpd


def stop(service):
    service.shutdown()
    service.server_close()
