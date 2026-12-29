"""明确的中文通知语法。无法解释的句子也必须返回，让核对者看到。"""

from __future__ import annotations

from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
import re
import unicodedata

TZ = timezone(timedelta(hours=8))
GROUP = r"(?:第?(?:\d{1,3}|[一二三四五六七八九十两]{1,3})|[甲乙丙丁戊己庚辛壬癸A-Za-z])(?:组|队)"
DAY = r"(?:(?:\d{4}年)?\d{1,2}月\d{1,2}[日号]|\d{4}-\d{1,2}-\d{1,2}|\d{1,2}/\d{1,2})"
CLOCK = r"\d{1,2}:\d{2}"
STAMP = DAY + CLOCK + r"(?:[-~–—至到]" + CLOCK + r")?"
MOVE = r"(?:调整至|调整到|改为|改到|改至|调到|调至|推迟至|提前至|挪到|移至|顺延至)"
UNSURE = r"暂定|待定|另行|取消|可能|预计|或许|若|如果|拟于|暂缓|计划|不再|推迟到下|无需|不用|不要|不必|不交|暂停|仅供|不改|不调|也许|是否|[?？]|有变|例外|除外"
GROUP_ALL = r"(?:请)?(?:所有小组|全体同学|全体|各小组|所有组|各组|各队|每组|大家|每队)?"
DIG = {
    "一": "1",
    "二": "2",
    "两": "2",
    "三": "3",
    "四": "4",
    "五": "5",
    "六": "6",
    "七": "7",
    "八": "8",
    "九": "9",
    "十": "10",
}


def compact(s):
    return re.sub(r"\s+", "", unicodedata.normalize("NFKC", s))


def key(s):
    def cv(m):
        x = m.group(0).lstrip("第")
        return DIG.get(x[:-1], x[:-1]) + x[-1]

    return re.sub(GROUP, cv, compact(s)).casefold()


def utc(t):
    return t.astimezone(timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z")


def as_dt(s):
    d = datetime.fromisoformat(s.replace("Z", "+00:00"))
    if d.tzinfo is None:
        raise ValueError("日程缺少时区")
    return d.astimezone(TZ)


@dataclass(frozen=True)
class Fact:
    source: str
    action: str = "review"  # move, deadline, ignore or review
    title: str = ""
    start: str = ""
    end: str = ""
    old: str = ""
    old_end: str = ""
    reason: str = ""


def stamp(v, year):
    """返回 UTC 时间和可选的结束时间。日期按所选日历年份解释。"""
    m = re.fullmatch(rf"({DAY})({CLOCK})(?:[-~–—至到]({CLOCK}))?", v)
    if not m:
        raise ValueError("时间格式不明确")
    ns = [int(n) for n in re.findall(r"\d+", m[1])]
    if len(ns) == 2:
        ns.insert(0, year)
    date = datetime(*ns, tzinfo=TZ)

    def time_of(clock):
        h, minute = map(int, clock.split(":"))
        return date.replace(hour=h, minute=minute)

    begin = time_of(m[2])
    finish = time_of(m[3]) if m[3] else None
    if finish is not None and finish <= begin:
        raise ValueError("区间不合法，跨日请人工核对")
    return utc(begin), utc(finish) if finish else ""


def parse_clause(source, year, role):
    z = compact(source).strip("。;,.，、")

    def unknown(why):
        return Fact(source, reason=why)

    if re.search(UNSURE, z):
        return unknown("含有未定、取消或条件语句，请核实原文")
    groups = re.findall(GROUP, z)
    if len(groups) > 1 or re.search(r"及|、|分别|其余|除.+外|同上|或|[和与].{0,5}[组队]", z):
        return unknown("涉及多组或多个条件，请拆成单项核对")
    if groups:
        if not re.fullmatch(GROUP, compact(role)):
            return unknown("请指定自己的组别")
        if key(groups[0]) != key(role):
            return Fact(
                source, "ignore", groups[0], reason=f"通知面向{groups[0]}，当前身份为{role}"
            )
    if not re.search(DAY + CLOCK, z):
        return unknown("需要明确的月、日和时间，不能推断相对日期")
    try:
        moved = re.fullmatch(rf"(.+?)(?:由|从)({STAMP}),?{MOVE}({STAMP})", z)
        direct = re.fullmatch(rf"(.+?){MOVE}({STAMP})", z)
        if moved or direct:
            m = moved or direct
            title = m[1]
            if re.search(rf"{DAY}|{CLOCK}|{MOVE}|[,:]|^(?:不要|请勿|原定)|截止", title):
                return unknown("改期的对象不明确")
            start, end = stamp(m[3] if moved else m[2], year)
            old, old_end = stamp(m[2], year) if moved else ("", "")
            if (
                old
                and not re.search(r"年|[0-9]{4}-", m[3])
                and as_dt(old).month == 12
                and as_dt(start).month == 1
            ):
                return unknown("跨年通知请写明新日期的年份")
            return Fact(source, "move", title, start, end, old, old_end)
        due = re.fullmatch(
            rf"{GROUP_ALL}(?:请)?(?:务必)?(?:在|于)?({DAY}{CLOCK})(?:之)?前(?:提交|上交|交齐|上传|交)(.+)",
            z,
        )
        limit = re.fullmatch(
            rf"(.+?)(?:仍然|仍旧|仍|依然)?(?:为|于|在)?({DAY}{CLOCK})(?:前)?截止", z
        )
        front = re.fullmatch(rf"(.+?)截止(?:时间)?(?:为|是|:)?({DAY}{CLOCK})", z)
        if due or limit or front:
            m = due or limit or front
            title, time = (m[2], m[1]) if due else (m[1], m[2])
            if not re.search(r"[A-Za-z\u4e00-\u9fff]", title) or re.search(
                rf"{DAY}|{CLOCK}|{MOVE}|[,;:]|改|并|以及|[及和与]|不|无需|禁止|须知|【|】", title
            ):
                return unknown("可能有多项任务或附加条件，请核实")
            start, _ = stamp(time, year)
            return Fact(source, "deadline", title + "截止", start, start)
    except (ValueError, OverflowError):
        return unknown("日期或时间无效，请检查原文")
    return unknown("暂不识别这种写法，请人工核对")


def extract(text, year, role, scope=""):
    if not isinstance(text, str) or not text.strip() or len(text) > 5000:
        raise ValueError("请提供 1 到 5000 个字符的通知")
    if not isinstance(role, str) or len(role) > 16:
        raise ValueError("请检查组别")
    ret = []
    if re.search(
        r"更正|勘误|作废|撤回|上条无效|以上无效|以.+为准|[。；;\n]\s*(?:时间|地点)?(?:另行通知|待定|取消)",
        text,
    ):
        return [Fact(text, reason="可能有跨句更正，请只保留核实后的通知再试")]
    for clause in re.split(r"[。；;\n\r]+", text):
        source = clause.strip()
        if not source:
            continue
        header = re.fullmatch(rf"【([^】]+)】(?:{DAY})?", compact(source))
        if header:
            if scope and key(header[1]) != key(scope):
                return [Fact(text, reason="通知标题与当前日历不一致，请切换课程后再试")]
            continue
        if "【" in source or "】" in source:
            return [Fact(text, reason="课程标题需要单独占一行，请先核对通知来源")]
        ret.append(parse_clause(source, year, role))
    if not ret or len(ret) > 40:
        raise ValueError("请提供 1 至 40 条独立语句")
    return ret
