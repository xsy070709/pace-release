"""运行 python -m pace.smoke，在本机临时端口实际收发 HTTP 请求。"""

import sys

from pace.phone import Client
from pace.server import start, stop
from pace.store import Store


def check(ok, reason):
    if not ok:
        raise RuntimeError(reason)


def exercise(sender, viewer):
    original = viewer.state()
    p = sender.preview(original, original["notice"])
    check(viewer.state() == original, "预览改动了日历")
    check(len(p["conflicts"]) == 1 and p["conflicts"][0]["minutes"] == 30, "重叠不符")
    additions = [r["id"] for r in p["rows"] if r["kind"] == "add"]
    partial = sender.selection(p, additions)
    check(partial["result_count"] == 4 and not partial["conflicts"], "部分选择不符")
    stale = viewer.preview(original, original["notice"])
    result = sender.commit(p, p["editable"])
    check(result["added"] == result["moved"] == 1 and not result["replayed"], "提交统计不符")
    check(sender.commit(p, p["editable"])["replayed"], "未识别重复提交")
    try:
        viewer.commit(stale, stale["editable"])
    except ValueError as e:
        if not str(e).startswith("409"):
            raise
    else:
        raise RuntimeError("旧预览覆盖了新版本")
    state = viewer.state()
    check(state["revision"] == result["revision"] and len(state["events"]) == 4, "另一端读回不符")
    again = sender.preview(state, original["notice"])
    check(not again["editable"], "重复粘贴产生额外写入")
    return state["name"]


def main():
    db = Store()
    httpd = None
    try:
        httpd = start(db)
        address = f"127.0.0.1:{httpd.server_port}"
        for case in ("A", "B"):
            name = exercise(Client(address, httpd.pin, case), Client(address, httpd.pin, case))
            print(name, "HTTP 回环通过。两客户端核对、部分选择、读回、重试及旧预览拒绝正常。")
    except (OSError, ValueError, RuntimeError) as e:
        print(f"HTTP 回环未通过。{e}", file=sys.stderr)
        return 1
    finally:
        if httpd is not None:
            stop(httpd)
        db.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
