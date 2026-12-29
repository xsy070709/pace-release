"""Exercise the same gateway as the phone, using only a temporary local calendar."""

import json
import secrets
import tempfile
import threading
from urllib.request import ProxyHandler, Request, build_opener

from pace.mobile import make_server
from pace.sync import host


def main():
    with tempfile.TemporaryDirectory() as folder, host(folder, 0) as (calendar, _):
        calendar.seed()
        token = secrets.token_urlsafe(32)
        gateway = make_server(calendar, "127.0.0.1", 0, token)
        thread = threading.Thread(target=gateway.serve_forever, daemon=True)
        thread.start()
        client = build_opener(ProxyHandler({}))

        def post(tool, **fields):
            req = Request(
                f"http://127.0.0.1:{gateway.server_port}/tools/{tool}",
                data=json.dumps(fields).encode(),
                headers={"Authorization": "Bearer " + token, "Content-Type": "application/json"},
            )
            with client.open(req, timeout=15) as response:
                return json.load(response)

        try:
            state = post("list_items")
            defense = next(e for e in state["events"] if "答辩" in e["title"])
            changes = [
                dict(action="move", uid=defense["uid"], title=defense["title"],
                     start="2026-12-23T11:00:00Z", end="2026-12-23T11:30:00Z",
                     source="第 2 组答辩改到 12 月 23 日 19:00–19:30"),
                dict(action="add", type="task", reminder_minutes=60, title="答辩 PPT 截止",
                     source="12 月 22 日 21:00 前交答辩 PPT，提前一小时提醒",
                     start="2026-12-22T13:00:00Z", end="2026-12-22T13:00:00Z"),
            ]
            preview = post("preview_changes", revision=state["revision"], changes=changes)
            print("临时日历预览", json.dumps(preview["rows"], ensure_ascii=False, indent=2))
            print("重叠分钟", [c["minutes"] for c in preview["conflicts"]])
            if input("仅修改本次临时日历。输入 y 确认两项，其他输入取消 ").strip().lower() != "y":
                return
            receipt = post("commit_changes", ticket=preview["ticket"],
                           revision=preview["revision"], ids=preview["editable"])
            print("逐项结果", receipt["results"])
            print("共享日历读回", len(post("list_items")["events"]), "条")
        finally:
            gateway.shutdown()
            gateway.server_close()
            thread.join()


if __name__ == "__main__":
    main()
