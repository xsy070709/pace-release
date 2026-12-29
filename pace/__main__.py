"""PACE 核对实验。python -m pace 打开桌面，python -m pace --demo 离线自检。"""

import argparse
import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
from pace.store import Store, ROOT, Conflict
from pace.phone import show
from pace.smoke import check


def report_read(path, case):
    command = [sys.executable, "-m", "pace", "--read", case, "--db", str(path)]
    return json.loads(subprocess.check_output(command, timeout=15, cwd=ROOT))


def demo():
    with TemporaryDirectory() as td:
        file = Path(td) / "demo.sqlite"
        store = Store(file)
        for case in ("A", "B"):
            baseline = report_read(file, case)
            print("\n", baseline["name"], baseline["role"], " 原始条数", len(baseline["events"]))
            text = baseline["notice"]
            p = store.propose(case, text, baseline["role"], baseline["revision"])
            show(p)
            check(report_read(file, case) == baseline, "预览改动了日程")
            old = store.propose(case, text, baseline["role"], baseline["revision"])
            ack = store.apply(case, p["ticket"], p["editable"])
            check(ack["added"] == ack["moved"] == 1 and ack["count"] == 4, "提交数量不符")
            print(f"确认后补记 {ack['added']} 条、改期 {ack['moved']} 条。")
            other = report_read(file, case)
            check(
                len(other["events"]) == 4 and other["revision"] == ack["revision"],
                "第二进程未读到写入后的版本",
            )
            print(f"第二进程重新读取，共 {len(other['events'])} 条。")
            check(store.apply(case, p["ticket"], p["editable"])["replayed"], "未重放成功回执")
            try:
                store.apply(case, old["ticket"], old["editable"])
                raise AssertionError("过期确认本应被拒绝")
            except Conflict:
                print("同一提交重试没有产生副本。已拒绝另一份过时的预览。")
            again = store.propose(case, text, other["role"], other["revision"])
            check(not again["editable"] and len(again["conflicts"]) == 1, "重复核对结果不符")
            print("重新粘贴，待写入 0 条，原冲突仍在。")
        store.close()


def main():
    p = argparse.ArgumentParser(description="PACE 本地日程核对原型")
    p.add_argument("--demo", action="store_true", help="临时日历，自动运行两组核对和跨进程读回")
    p.add_argument("--lan", action="store_true", help="仅在可信私有网络内启用终端客户端联调")
    p.add_argument("--port", type=int, default=8765)
    p.add_argument("--db", default=str(ROOT / "pace-lab.sqlite"), help="本地测试库路径")
    p.add_argument("--read", metavar="A或B", help="从已有数据库读回 JSON")
    p.add_argument("--extra", help="载入一份额外样例 JSON 作为场景 C")
    args = p.parse_args()
    if args.demo:
        return demo()
    if args.read and (args.extra or args.read not in ("A", "B")):
        p.error("--read 只能用于已保存的 A 或 B 样例")
    if args.read and not Path(args.db).is_file():
        p.error("未找到现有数据库")
    if args.extra and args.lan:
        p.error("自带通知只允许本地核对")
    if args.extra:
        args.db = ":memory:"
    store = Store(args.db, args.extra)
    service = None
    try:
        if args.read:
            print(json.dumps(store.get(args.read)))
            return
        if args.lan:
            from pace.server import start

            service = start(store, lan=True, port=args.port)
            print("局域网端口", service.server_port, "配对码", service.pin, flush=True)
        from pace.desk import run

        run(store, service)
    finally:
        if service:
            from pace.server import stop

            stop(service)
        store.close()


if __name__ == "__main__":
    main()
