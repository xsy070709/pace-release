"""独立的 Python 终端客户端。复制本文件到手机即可，无第三方依赖。"""

import sys
import json
from urllib import request, error
from datetime import datetime, timedelta, timezone
import ipaddress


class Client:
    def __init__(self, address, pin, calendar="A"):
        ip, sep, port = address.partition(":")
        ip = "127.0.0.1" if ip == "localhost" else ip
        addr = ipaddress.IPv4Address(ip)
        if not (addr.is_private or addr.is_loopback) or addr.is_multicast:
            raise ValueError("演示仅连接本机或内网 IPv4 地址")
        self.base = f"http://{ip}:{int(port) if sep else 8765}/v1/{calendar}"
        self.headers = {"Authorization": "Bearer " + pin, "Content-Type": "application/json"}
        self.session = request.build_opener(request.ProxyHandler({}))

    def call(self, op="", payload=None):
        data = None if payload is None else json.dumps(payload, ensure_ascii=False).encode()
        req = request.Request(self.base + op, data=data, headers=self.headers)
        try:
            with self.session.open(req, timeout=6) as resp:
                return json.load(resp)
        except error.HTTPError as e:
            raise ValueError(f"{e.code}  " + json.load(e)["error"]) from e

    def state(self):
        return self.call()

    def preview(self, state, text, role=None):
        return self.call(
            "/preview",
            {
                "revision": state["revision"],
                "notice": text,
                "role": state["role"] if role is None else role,
            },
        )

    def commit(self, proposal, ids):
        return self.call("/commit", {"ticket": proposal["ticket"], "ids": ids})

    def selection(self, proposal, ids):
        return self.call("/selection", {"ticket": proposal["ticket"], "ids": ids})


def local(s):
    t = datetime.fromisoformat(s.replace("Z", "+00:00"))
    return t.astimezone(timezone(timedelta(hours=8)))


def when(e):
    if not e:
        return ""
    if e.get("all_day"):
        return e["start"] + " 全天"
    a, b = local(e["start"]), local(e["end"])
    return a.strftime("%m/%d %H:%M") + ("–" + b.strftime("%H:%M") if a < b else "")


def show(p):
    label = {
        "add": "补记",
        "move": "改期",
        "same": "已记",
        "ignore": "不相关",
        "duplicate": "重复",
        "review": "待核实",
    }
    for r in p["rows"]:
        times = when(r["after"])
        if r["kind"] == "move":
            times = when(r["before"]) + " → " + times
        print(f"  {r['id']+1}. {label[r['kind']]}  {r['title']}  {times}")
        print("     " + r["reason"] + "\n     原句  " + r["source"])
    for c in p["conflicts"]:
        print(f"  冲突  {when(c)}  {' / '.join(c['titles'])}  {c['minutes']} 分钟")


def main():
    address = (
        sys.argv[1] if len(sys.argv) > 1 else input("电脑内网 IPv4 地址（可带端口） > ").strip()
    )
    code = input("配对码 > ").strip()
    c = input("样例 A / B [A] > ").strip().upper() or "A"
    api = Client(address, code, c)
    while True:
        state = api.state()
        print("\n" + state["name"] + "   " + state["role"] + "   北京时间")
        print("读回版本", state["revision"])
        for e in state["events"]:
            print("  " + when(e) + "   " + e["title"])
        print("\n" + state["notice"])
        line = input("回车核对上面的通知，或粘贴一行新通知，q 退出 > ").strip()
        if line.lower() == "q":
            return
        try:
            p = api.preview(state, line or state["notice"])
        except ValueError as e:
            print(e)
            continue
        show(p)
        if not p["editable"]:
            print("没有可直接写入的变化。")
            continue
        print("可写入编号  " + ", ".join(str(i + 1) for i in p["editable"]))
        t = input("输入要确认的编号（逗号分隔），全部确认输入 y，回车跳过 > ").strip()
        if t:
            try:
                ids = (
                    p["editable"]
                    if t.lower() == "y"
                    else [int(v) - 1 for v in t.replace("，", ",").split(",")]
                )
                impact = api.selection(p, ids)
                print(
                    f"本次选中 {len(ids)} 项，写入后共 {impact['result_count']} 条，重叠 {len(impact['conflicts'])} 处。"
                )
                for clash in impact["conflicts"]:
                    print(when(clash), " / ".join(clash["titles"]))
                if input("确认写入？输入 y 确认，回车放弃 > ").strip().lower() != "y":
                    continue
                r = api.commit(p, ids)
                print(f"已保存。补记 {r['added']}，改期 {r['moved']}，共 {r['count']} 条。")
                print("提交版本", r["revision"])
            except ValueError as e:
                print(e)


if __name__ == "__main__":
    try:
        main()
    except (KeyboardInterrupt, EOFError):
        pass
    except (OSError, ValueError) as e:
        sys.exit(f"连接或操作未完成。重新读取日历核实状态。{e}")
