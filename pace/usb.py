"""Sync explicitly selected Android calendars over an authorized USB connection."""
import argparse
import hashlib
import json
import re
import shlex
import subprocess
import threading
from datetime import datetime, timezone
from pathlib import Path

from pace.mobile import reconcile
from pace.sync import desktop, host


def stamp(ms):
    return datetime.fromtimestamp(int(ms) / 1000, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def millis(value):
    return int(datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()) * 1000


class Phone:
    def __init__(self, adb, sources, directory, target=None):
        self.adb = adb
        self.serial = self.run("get-serialno").strip()
        if not self.serial or self.serial == "unknown":
            raise RuntimeError("请连接一台已授权的安卓手机")
        self.device = hashlib.sha256(self.serial.encode()).hexdigest()
        self.sources = set(sources)
        self.target = target
        if target is not None and target not in self.sources:
            raise ValueError("接收日历必须在已选来源中")
        self.file = Path(directory) / (self.device + ".json")
        self.state = json.loads(self.file.read_text(encoding="utf-8")) if self.file.exists() else {}

    def run(self, *args):
        p = subprocess.run([self.adb, *args], capture_output=True, encoding="utf-8", timeout=20)
        if p.returncode or "[ERROR]" in p.stderr or p.stderr.strip().startswith("Error"):
            raise RuntimeError("手机不可用或拒绝访问，请检查 USB 授权和日历权限")
        return p.stdout

    def content(self, op, table, *args):
        cmd = shlex.join(["content", op, "--uri", "content://com.android.calendar/" + table, *args])
        return self.run("-s", self.serial, "shell", cmd).rstrip("\r\n")

    def query(self, table, fields, where):
        out = self.content("query", table, "--projection", ":".join(fields), "--where", where)
        if out == "No result found.":
            return []
        pattern = r"Row: \d+ " + ", ".join(k + r"=(.*?)" for k in fields)
        rows = []
        for line in out.splitlines():
            m = re.fullmatch(pattern, line)
            if not m:
                raise ValueError("手机返回了无法安全拆分的数据，已停止本轮同步")
            rows.append(m.groups())
        if not rows:
            raise ValueError("未收到手机日历查询结果")
        return rows

    def read(self):
        ids = ",".join(str(int(i)) for i in sorted(self.sources))
        calendars = self.query("calendars", ["_id", "account_type", "account_name", "name"],
                               f"_id IN ({ids}) AND calendar_access_level>=500")
        keys = {int(row[0]): hashlib.sha256(json.dumps(row).encode()).hexdigest() for row in calendars}
        if set(keys) != self.sources:
            raise ValueError("来源日历不存在或不具备编辑权限")
        for k, v in keys.items():
            if self.state.setdefault("calendar:" + str(k), v) != v:
                raise ValueError("日历编号已被其他账户复用，请重新选择")
        self.save()
        rows = self.query("events", ["calendar_id", "_id", "dtstart", "dtend", "customAppUri", "title"],
                          f"calendar_id IN ({ids}) AND deleted=0 AND allDay=0 AND dtend IS NOT NULL "
                          "AND dtstart IS NOT NULL AND rrule IS NULL AND rdate IS NULL AND original_id IS NULL "
                          "AND (eventStatus IS NULL OR eventStatus<>2) AND hasAttendeeData=0")
        result = {}
        for cal, row, start, end, tag, title in rows:
            if not all(v.isdecimal() for v in (cal, row, start, end)) or int(cal) not in keys:
                raise ValueError("日程标识或时间无效")
            if title in ("", "NULL") or title != title.strip() or len(title) > 300 or int(end) < int(start):
                continue
            key = cal + ":" + row
            if tag.startswith("pace-usb-") and tag in self.state:
                self.state["uid:" + key], self.state[key] = self.state.pop(tag)
                self.save()
            if tag.startswith("pace-usb-") and "uid:" + key not in self.state:
                raise ValueError("电脑接收记录缺少映射，请恢复原来的同步目录")
            item = dict(id=key, title=title, start=stamp(start), end=stamp(end),
                        base=self.state.get(key, ""))
            if "uid:" + key in self.state:
                item["uid"] = self.state["uid:" + key]
            result[key] = item
        return result

    def sync(self, calendar):
        local = self.read()
        result = reconcile(calendar, self.device, list(local.values()), self.target is not None)
        changed = 0
        for event in result["events"]:
            key = event["id"]
            before = local[key]
            if any(before[k] != event[k] for k in ("start", "end", "title")):
                cal, row = map(int, key.split(":"))
                title = before["title"].replace("'", "''")
                check = (f"_id={row} AND calendar_id={cal} AND deleted=0 AND title='{title}' "
                         "AND allDay=0 AND rrule IS NULL AND rdate IS NULL AND hasAttendeeData=0 "
                         f"AND dtstart={millis(before['start'])} AND dtend={millis(before['end'])}")
                self.content("update", "events", "--where", check, "--bind", "title:s:" + event["title"].replace(":", "\\:"),
                             "--bind", f"dtstart:l:{millis(event['start'])}",
                             "--bind", f"dtend:l:{millis(event['end'])}")
                actual = self.read().get(key)
                if not actual or any(actual[k] != event[k] for k in ("start", "end", "title")):
                    raise RuntimeError("手机原记录已变化或写入失败，请重新核对")
                changed += 1
            self.state[key] = event["base"]
        for event in result["incoming"]:
            if event["uid"] in self.state.values():
                continue
            tag = "pace-usb-" + hashlib.sha256(event["uid"].encode()).hexdigest()
            condition = f"calendar_id={self.target} AND customAppUri='{tag}' AND deleted=0"
            rows = self.query("events", ["_id"], condition)
            if not rows:
                self.state[tag] = [event["uid"], event["base"]]
                self.save()
                self.content("insert", "events", "--bind", f"calendar_id:l:{self.target}",
                             "--bind", "title:s:" + event["title"].replace(":", "\\:"), "--bind", "customAppUri:s:" + tag,
                             "--bind", "eventTimezone:s:Asia/Shanghai",
                             "--bind", f"dtstart:l:{millis(event['start'])}",
                             "--bind", f"dtend:l:{millis(event['end'])}")
                rows = self.query("events", ["_id"], condition)
            if len(rows) != 1:
                raise RuntimeError("无法唯一定位电脑接收日程")
            key = f"{self.target}:{int(rows[0][0])}"
            self.state["uid:" + key] = event["uid"]
            self.state[key] = event["base"]
            self.state.pop(tag, None)
            changed += 1
        self.save()
        return len(result["events"]), changed, len(result["conflicts"]), len(result["missing"])

    def save(self):
        temp = self.file.with_suffix(".tmp")
        temp.write_text(json.dumps(self.state), encoding="utf-8")
        temp.replace(self.file)


def main():
    parser = argparse.ArgumentParser(description="选定手机日历，与本机 PACE 同步")
    parser.add_argument("--adb", default="adb")
    parser.add_argument("--sources", type=int, nargs="+")
    parser.add_argument("--list", action="store_true", help="仅列出可编辑日历，不读取事件")
    parser.add_argument("--port", type=int, default=5232)
    parser.add_argument("--once", action="store_true")
    parser.add_argument("--target", type=int, help="接收电脑新建日程的日历编号")
    args = parser.parse_args()
    folder = Path(__file__).resolve().parents[1] / ".local" / "sync"
    if args.list:
        phone = Phone(args.adb, [], folder)
        for cid, kind, label in phone.query("calendars", ["_id", "account_type", "calendar_displayName"],
                                            "calendar_access_level>=500"):
            print(cid, kind, label)
        return
    if not args.sources:
        parser.error("请用 --list 查看可用日历，再用 --sources 指定编号")
    with host(folder, args.port) as (calendar, _):
        phone = Phone(args.adb, args.sources, folder, args.target)
        def run():
            print("已核对 %d，回写 %d，冲突 %d，远端缺失 %d" % phone.sync(calendar), flush=True)
        run()
        if args.once:
            return
        stop = threading.Event()
        def watch():
            while not stop.wait(3):
                try:
                    run()
                except (RuntimeError, OSError, ValueError, subprocess.TimeoutExpired) as error:
                    print("本轮未完成，稍后重试", type(error).__name__, flush=True)
        worker = threading.Thread(target=watch, daemon=True)
        worker.start()
        try:
            desktop(calendar)
        finally:
            stop.set()
            worker.join()


if __name__ == "__main__":
    main()
