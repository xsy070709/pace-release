"""Local checks between model proposals and the personal calendar preview."""
import re
from collections import Counter
from datetime import date, timedelta

from pace.extract import GROUP, MOVE, as_dt, compact, key


_DATE = re.compile(r"(?<!\d)(\d{4})[年/-](\d{1,2})[月/-](\d{1,2})(?:日|号)?(?!\d)")
_FOLLOWUP = re.compile(r"我指的|我是说|那一?场|上一条|刚才|补充|更正|说的是|另一场")
_PENDING = re.compile(r"暂定|待定|待确认|还没定|拟改|另行通知|不改到|不调到|先别安排|尚未确定")
_STATUS = re.compile(
    r"^(?:(?:这|本|该)(?:项|条|次)?(?:任务|安排|活动|通知|会议|改期)?|此项)?"
    r"(?:但|不过)?(?:具体|最终|确切)?(?:截止|开始|结束|交付|提交)?(?:时间|时刻|日期|安排|改期)?"
    r"(?:仍|已|暂时|还|将|请|先|为|:)?"
    rf"(?:{_PENDING.pattern}|取消|撤销|作废|撤回|暂不安排|未定|暂缓|未确定|未确认)"
    r"(?:(?:这|该|本)(?:一)?(?:项|条|次)(?:任务|安排|活动|通知|改期)?)?$")
# "说明书后天提交" is an action, not a field headed by "说明".
_DETAIL = re.compile(r"^(?:(?:地点|地址|联系人|负责人|会场|教室|备注)|"
                     r"说明(?:[:为是]|如下)).+")
_RETRACT = re.compile(r"(?:忽略|撤销|作废|撤回|取消)(?:刚才|上[一条则个]{1,3}|前一条)(?:的)?(?:通知|改期|调整|消息|安排)?"
                      r"|(?:刚才|上[一条则个]{1,3}|前一条)(?:的)?(?:通知|改期|调整|消息|安排)?(?:已)?(?:撤销|取消|作废|撤回)")
# Retain the question mark on the uncertain clause, not on the next instruction.
_SPLIT = re.compile(r"[。；;！!\r\n]+|(?<=[?？])")
_ALL = re.compile(r"^(?:另|另外|还)?(?:请)?(?:各组|各小组|每组|各队|每队|所有人|所有组|全体|大家)")
_IDENTITY = re.compile(rf"我(?:是|在|属于)({GROUP})")
_TO_GROUP = re.compile(GROUP)
_JOIN = re.compile(r"(?:同学|成员)?(?:和|及|以及|与|、|&)")
# Match the modifier between a negation and its verb, not an arbitrary
# substring of a whole sentence. E.g. "交图无需彩印" still requires a drawing.
_NUM = r"[\d一二三四五六七八九十两零〇]{1,4}"
_WEEKDAY = r"(?:本|这|下|上)?(?:周|星期|礼拜)[一二三四五六日天1-7]"
_DAY = (rf"(?:{_WEEKDAY}|(?:(?:{_NUM}年)?{_NUM}月)?{_NUM}[日号]|"
        r"\d{1,4}[-/]\d{1,2}(?:[-/]\d{1,2})?|(?:今|明|后|大后|昨)[天日]|今晚|明早|明晚)")
_PERIOD = r"(?:凌晨|早上|上午|中午|下午|晚上|下班|上课|放学)"
_CLOCK = rf"(?:{_NUM}(?::\d\d|(?:点|时)(?:半|{_NUM}分?)?))"
_TIME = rf"(?:{_PERIOD}{_CLOCK}?|{_CLOCK})"
_WHEN = rf"(?:在|于)?(?:{_DAY}(?:\({_WEEKDAY}\))?{_TIME}?|{_TIME})(?:[之以]?[前后内])?"
_ADVERB = r"(?:再次|再|另行|按时)"
_NO_ACTION = re.compile(r"(?:无需|不必|不用|不需要|不再|不要|请勿|禁止|取消)"
                        rf"(?:{_ADVERB}?{_WHEN})?{_ADVERB}?"
                        r"(?:交(?!通|流|换|接)|提交|上传|汇报|参加|出席|报名|安排|改期|调整|召开|开会|签到)")
_MONTH_DAY = re.compile(r"(?<!\d)(?:(\d{4})[年/-]|(今年|明年|去年))?(\d{1,2})[月/-](\d{1,2})(?:日|号)?(?!\d)")
_CANCEL_MOVE = re.compile(r"(?:^|[,，:：])(?:请|原定的)?([^,，:：]{2,40}?)(?:的)?(?:改期|调整)(?:已)?(?:取消|撤销|作废)")
_DAYS = {"昨天": -1, "今天": 0, "今晚": 0, "明天": 1, "明早": 1, "明晚": 1,
         "后天": 2, "大后天": 3}
_RELATIVE = re.compile("|".join(sorted(_DAYS, key=len, reverse=True)))
_SHIFT = re.compile(r"(下班|放学|收工)[之以]?前")
_SHIFT_REMINDER = re.compile(r"(?:请|并|记得|要)?提前[^,]{1,16}?(?:提醒|喊|叫|通知)我?$")
_DURATION = re.compile(rf"(?:开|时长|持续|共)(?:为)?(?:{_NUM}|半)(?:个)?(?:分钟|小时)")
_CALENDAR_COMMAND = re.compile(
    r"^(?:另(?:外)?|再)?(?:请|麻烦)?(?:帮我|给我)?(?:新建|创建|新增|添加|查询|查看|看看|列出|删除|移除).+"
    r"|^(?:另(?:外)?|再)(?:约|安排).+")
_REQUEST_DAY = re.compile(_DAY)
# Treat a clock and its modifiers as one unit. "上课" can itself be the
# subject of a new request, even though it also occurs in timing fields.
_TEMPORAL = re.compile(
    rf"{_DAY}|凌晨|早上|上午|中午|下午|晚上|傍晚|早晨|夜里|下班|放学|收工|"
    rf"{_NUM}(?::[0-9]{{1,2}}|[点时](?:半|[一三]刻|{_NUM}分?)?)(?:钟|整)?|{_NUM}分")
_QUALIFIER = re.compile(
    r"差不多|大概|大约|约莫|左右|前后|之前|以后|可以|就好|就行|应该|差一刻|截止|时间|时刻|"
    r"安排在|定在|改成|改为|那就|不确定|还没定|准时|大致|[约吧吗呢啊是将在于的就整前后钟到至多,。:!?、()~–—-]")
_CLOCK_POINT = (
    r"(上午|下午|晚上|早上|中午)?"
    r"([0-9]{1,2}|十[一二]?|[一二三四五六七八九两])(?::([0-9]{2})|[点时](半|[0-9]{1,2}分?)?)"
    r"(?:钟|整)?([?吗]*)")
_CLOCK_REPLY = re.compile(r"(?:是|就|改成|定在|下班时间是)?" + _CLOCK_POINT + r"[。!]?")
_WALL = r"(凌晨|上午|下午|晚上|中午)?([0-9]{1,2}):([0-9]{2})"
_HOUR_RANGE = re.compile(r"(?<!\d)([0-9]{1,2})[点时]([-–—~至到])([0-9]{1,2})[点时](?![\d半一三])")
_INTERVAL = re.compile(rf"(?<![\d:]){_WALL}[-–—~至到](次日|翌日)?{_WALL}(?!\d)")
_END_DAY = re.compile(r"(?:次日|翌日|大后天|后天|明天|今天|昨天|(?:\d{4}年)?\d{1,2}月\d{1,2}[日号])")
_END_POINT = rf"{_END_DAY.pattern}?{_WALL}"
_FINISH_LABEL = r"结束(?:时间|时刻)?[为是在于:]?"
_FINISH = re.compile(
    rf"(?:{_END_DAY.pattern}{_FINISH_LABEL}{_WALL}|{_FINISH_LABEL}{_END_POINT}|"
    rf"{_END_POINT}(?:准时|正式)?(?:结束|散会)|(?:到|至){_END_POINT}为止)")
# The endpoint grammar need not know every possible closing verb. Retain
# unassigned clocks on the same subject so they cannot disappear in a quote.
_EXPLICIT_CLOCK = re.compile(rf"(?<![0-9]){_CLOCK}(?![0-9])")
_REMINDER_CLOCK = re.compile(
    rf"(?:并|请|记得)?(?:在|于)?(?:{_DAY})?{_PERIOD}?{_CLOCK}(?:提醒|喊|叫|通知)我?(?:一下)?$"
    rf"|(?:并|请)?提醒(?:我)?(?:时间)?[为是:]?(?:在|于)?(?:{_DAY})?{_PERIOD}?{_CLOCK}$")
_NEW_ACTION = re.compile(r"提交|上交|交付|上传|前交|前发|前完成|提醒我|新建|创建|新增|添加|另约|另行安排")
_TIME_SUBJECT = re.compile(r"^(?:开始|结束|起止|具体|最终)?(?:时间|时刻|日期)|^(?:预计|预定|拟|将|计划|安排在|最[迟晚早])")
_BEFORE_CLOCK = re.compile(
    rf"(?:{_DAY}|次日|翌日|{_PERIOD}|预计|最晚|最迟|最早|直到|不超过|不得晚于|延续|"
    r"截止|截至|约莫|大约|大概|将于|请于|不晚于|在|于|到|至|约|才|前|后|:){1,8}$")
_OTHER_START = re.compile(r"(?:[^0-9:]{2,}(?:开始|开场|开幕)|(?:另有|另开|参加|开始|安排|开|有).{2,})$")


def _clock_continuation(part, owner, has_fields):
    """Unlabelled clock on this item, rather than a separately named action."""
    clock = _EXPLICIT_CLOCK.search(part)
    if not clock or _NEW_ACTION.search(part):
        return False
    if _DATE.search(owner) and "通知" in owner and not re.search(MOVE, owner):
        return False
    if not (has_fields or _EXPLICIT_CLOCK.search(owner) or re.search(MOVE, owner)):
        return False
    prefix = part[:clock.start()]
    if _TIME_SUBJECT.match(prefix):
        return True
    if re.search(MOVE, prefix):
        return False
    name = _BEFORE_CLOCK.sub("", prefix).removesuffix("的")
    if name:
        # A directional complement introduces a limit even if the verb
        # was not in the endpoint grammar. A separate named subject resets it.
        return name in owner or prefix.endswith(("到", "至"))
    return not _OTHER_START.fullmatch(part[clock.end():])


def _event_part(part):
    if _DETAIL.match(part) or _SHIFT_REMINDER.fullmatch(part):
        return ""
    # Inline fields and reminders are not event endpoints either.
    part = re.split(r"(?:备注|说明|地点|地址)(?:改为|改成|为|是|:)", part, maxsplit=1)[0]
    reminder = _REMINDER_CLOCK.search(part)
    if reminder and (not reminder.start() or _EXPLICIT_CLOCK.search(part[:reminder.start()])):
        part = part[:reminder.start()]
    return part


_LENGTH = re.compile(
    r"(?:持续|历时|时长|共)(?:为|是|:)?(?:(半|[0-9]{1,3})个?小时(?:([0-9]{1,2})分钟)?|([0-9]{1,5})分钟)")
_TIME_PART = re.compile(rf"(?:{_WALL}(?:开始)?|{_FINISH.pattern}|{_LENGTH.pattern}|{_INTERVAL.pattern})")
_FIELD_SUFFIX = re.compile(rf"(?:{_FINISH.pattern}|{_LENGTH.pattern})$")
_TIME_HINT = re.compile(
    r"(?:结束(?:时间|时刻|[为是在于:]|(?=\d))|持续|历时|时长|"
    r"(?:预计|将于|请于|在|于)?[0-9一二三四五六七八九十两年月日号点时分半刻昨今天明后次翌凌晨早上下午晚中:：/\-]{1,40}结束)")
_READ_REQUEST = re.compile(r"^(?:请)?(?:帮我)?(?:查|看看|列出|请问|有哪些)")
_WRITE = r"(?:新增|新建|添加|创建|删除|改期|改到|改至|移至|写入|修改|更新|保存|移除|安排好|同步)"
_WRITE_COMMAND = re.compile(
    rf"{MOVE}|(?:改|调|调整|挪|移|延|顺延|推迟|提前|更改|变更|定)(?:到|至|为|成|在)|"
    r"(?:并|然后|再|帮我|请)(?:把|将|记|安排|改期|新增|创建|删除|保存|修改|更新)")
_WRITE_REQUEST = re.compile(
    rf"{_WRITE}|{_WRITE_COMMAND.pattern}|(?:^|[天日号点时分0-9])安排(?=[^,?。!])|记到日历|设置提醒|删掉|清空(?:地点|备注|说明)")
_WRITE_CLAIM = re.compile(
    rf"(?:已(?:经)?(?:[帮为替][你您])?(?:成功|完成)?(?:[把将][^。!?！？,，;；]{{1,200}}?)?"
    rf"{_WRITE}(?!的(?:日程|任务|事项|安排|提醒|记录))|"
    rf"(?<![没未不]){_WRITE}(?:成功|完毕|好了|完成|到了|了(?!吗))|搞定|办妥)")
# For a write request retain only recognisable questions, conflicts and
# readbacks. A trailing question mark alone never authenticates a sentence.
_EXPLANATION = re.compile(
    r"(?:请(?:问|核对|确认|说明|提供|补充|选择)[^,。!?;]{0,80}|"
    r"[^,。!?;]{0,60}(?:几点|哪天|哪一[天项场个]|什么时候|是什么|多久|是否正确)[呢吗]?|"
    r"[^,。!?;]{0,60}(?:冲突|重叠)(?:,请(?:核对|确认))?|"
    r"(?:没有|未找到|找不到|无|缺少|当[日天]没有)[^,。!?;]{1,60}|"
    r"(?:查询到|查到|我查到了|看看|以下是|我已(?:经)?(?:把|将))?[^,。!?;]{0,30}"
    r"(?:已(?:保存|创建)的(?:日程|任务|事项|安排|提醒|记录)|列在下方)(?:列出来了)?)"
    r"[。!?]?")
_AFFIRMATIVE = re.compile(r"已(?!保存的|创建的)|成功|完毕|好了|搞定|办妥|完成了")
_HOURS = {s: n for n, s in enumerate("零一二三四五六七八九十")}
_HOURS.update({"两": 2, "十一": 11, "十二": 12})


def _requested(request):
    for part in _clauses(request):
        if _READ_REQUEST.match(part) and not _WRITE_COMMAND.search(part):
            continue
        if _WRITE_REQUEST.search(part):
            return True
    return False


def _write_message(editable):
    return "本轮仅供预览，未写入日历。" if editable else "本轮未写入日历。"


def _explanation(notes):
    safe = []
    for line in re.split(r"(?<=[。!?！？；;])|[\r\n]+", notes):
        words = compact(line)
        if not _EXPLANATION.fullmatch(words) or _WRITE_CLAIM.search(words):
            continue
        # A statement that an existing item was listed is a readback.
        if _AFFIRMATIVE.search(re.sub(r"^我已(?:经)?[把将](?=.*列)", "", words)):
            continue
        safe.append(line.strip())
    return "".join(safe)


def preview_text(notes, *, candidates=False, request=""):
    """Only program code may describe the outcome of a proposed write."""
    if not candidates and "待确认的预览，未核实写入：" in notes:
        return "助手没有生成可确认的操作，日历未变更，请重试。"
    explicit = _requested(request)
    claim = _WRITE_CLAIM.search(compact(notes))
    if not (explicit or candidates or claim):
        return notes
    explanation = _explanation(notes)
    if not explicit and not claim and explanation == notes:
        return notes
    return _write_message(candidates) + ("\n助手说明：" + explanation if explanation else "")


def preview_result(result, request):
    """Finalize *after* duplicate detection, before transport and storage."""
    count = len(result["editable"])
    message = _write_message(count)
    result["calendar_write"] = dict(state="not_written", editable_count=count, message=message)
    notes = result["notes"]
    if result["rows"] or _requested(request) or notes.startswith((_write_message(True), _write_message(False))):
        detail = notes.removeprefix(_write_message(True)).removeprefix(_write_message(False)).lstrip()
        if not detail:
            if count:
                detail = "请逐项核对后确认。"
            elif result["rows"]:
                detail = "与现有安排一致，无需再次写入。"
            else:
                detail = "请核对日历或补充具体要求。"
        result["notes"] = message + "\n" + detail
    return result


def _time_field(part, owner):
    """True for a parsed field, False for unresolved timing, None for another subject."""
    if _TIME_PART.fullmatch(part):
        return True
    for pattern, parsed in ((_FIELD_SUFFIX, True), (_TIME_HINT, False)):
        field = pattern.search(part)
        if field:
            name = part[:field.start()].removesuffix("的")
            if not field.start() or (name and name in owner):
                return parsed
    return None


def _time_only(text):
    """A date, clock and qualifiers by themselves do not identify an activity."""
    return not _QUALIFIER.sub("", _TEMPORAL.sub("", text))


def _independent_request(text):
    # Recognize the structure, not a vocabulary of activity names. Both
    # "明天八点做模型" and "做模型，明天八点" supply a subject of their own.
    return bool(_CALENDAR_COMMAND.match(text) or (_REQUEST_DAY.search(text) and not _time_only(text)))


def _names_subject(text, title):
    """A routing guess cannot grant authority over an unnamed record."""
    if not isinstance(title, str):
        return False
    name = compact(title).casefold()
    if not name or _time_only(name) or _STATUS.fullmatch(name):
        return False
    # A clock, deadline or acknowledgement is not an activity. Check the
    # real user turn, never a model-authored source or a fabricated move title.
    if re.fullmatch(r"(?:再|待|需|稍后|还要)?确认|(?:应该|可以|没问题|行|好)+(?:了|的)?", name):
        return False
    return name in text.casefold()


def _reply_time(match):
    """Do not infer AM/PM from a short reply such as 六点."""
    period, hour, digits, spoken, question = match.groups()
    if question:
        return None
    value = int(hour) if hour.isdigit() else _HOURS[hour]
    minute = 30 if spoken == "半" else int((digits or spoken or "0").rstrip("分"))
    if minute > 59 or value > 23:
        return None
    if period == "中午":
        if value != 12:
            return None
    elif period:
        if not 1 <= value < 12:
            return None
        value += 12 if period in ("下午", "晚上") else 0
    elif 1 <= value <= 12 and not (digits and (hour.startswith("0") or value == 12)):
        return None
    return f"{value:02d}:{minute:02d}"


def _deadline_body(part, header):
    if not header:
        return part
    tail = part[_DATE.search(part).end():]
    return re.sub(rf"^{_PERIOD}?{_CLOCK}", "", tail)


def _cutoff_name(text):
    """Compare named submissions conservatively. A time alone cannot pick a target."""
    if not isinstance(text, str):
        return ""
    name = compact(text).strip(":").removesuffix("截止")
    return re.sub(r"^(?:提交|上交|发送|上传|交|发(?!票))|(?:提交|上交|发送|上传|交|发)$", "", name)


def _cutoff_minutes(text):
    """Recognize one standalone reminder, not the meeting duration."""
    if not _SHIFT_REMINDER.fullmatch(text):
        return None
    m = re.search(r"提前([0-9]{1,5}|[一二三四五六七八九]?十[一二三四五六七八九]?|[一二三四五六七八九两半])"
                  r"(?:个)?(分钟|小时|天)(?=提醒|喊|叫|通知)", text)
    if not m:
        return None
    if m[1] == "半":
        return 30 if m[2] == "小时" else None
    if "十" in m[1]:
        tens, units = m[1].split("十")
        count = 10 * _HOURS.get(tens, 1) + _HOURS.get(units, 0)
    else:
        count = int(m[1]) if m[1].isdigit() else _HOURS[m[1]]
    return count * {"分钟": 1, "小时": 60, "天": 1440}[m[2]]


def _reminder_scopes(sentences):
    """Bind a separate reminder to its own clause, across a duration or venue."""
    owners, reminders = [], {}
    for i, part in enumerate(sentences):
        suffix = _SHIFT_REMINDER.search(part)
        detail = (suffix and not suffix.start()) or _DURATION.fullmatch(part) or _DETAIL.match(part)
        owner = owners[-1] if owners and detail else i
        owners.append(owner)
        if suffix:
            reminders.setdefault(owner, []).append(suffix[0])
    return owners, reminders


def _cutoff_label(body, scope):
    # Called only after checking membership. Remove an address at the front,
    # never a group in the task title ("提交第一组材料").
    body = _SHIFT_REMINDER.sub("", re.sub(r"^:?(?:请|务必)?", "", body))
    if scope:
        body = re.sub(rf"^{GROUP}(?:(?:、|和|及|以及|与|&){GROUP})*(?:同学|成员)?:?", "", body)
    elif _ALL.match(body):
        body = _ALL.sub("", body, count=1)
    label = re.sub(rf"(?:需要|必须|得|要)?(?:在|于)?{_DAY}?{_SHIFT.pattern}", "", body)
    return _cutoff_name(re.sub(r"^:?(?:请|务必)", "", label))


def _cutoffs(sentences, posted):
    """Locate cutoff times, excluding the notice timestamp and reminder times."""
    cutoffs = {}
    for i, part in enumerate(sentences):
        marker = _SHIFT.search(part)
        if not marker:
            continue
        body = _deadline_body(part, i == 0 and posted)
        clocks = {_reply_time(m) for m in re.finditer(_CLOCK_POINT, body)
                  if not re.match(r"(?:前|时)?(?:提醒|喊|叫|通知)", body[m.end():])}
        # Only an adjacent, standalone definition can complete the deadline.
        for j in (i - 1, i + 1):
            if not 0 <= j < len(sentences):
                continue
            word = marker[1]
            match = (re.fullmatch(rf"(?:我)?{_CLOCK_POINT}{word}", sentences[j])
                     or re.fullmatch(rf"(?:我(?:的)?)?{word}(?:时间)?[为是:]?{_CLOCK_POINT}", sentences[j]))
            if j == i + 1 and not match:
                match = re.fullmatch(rf"{_CLOCK_POINT}截止", sentences[j])
            if match:
                clocks.add(_reply_time(match))
        cutoffs[i] = (marker[1], next(iter(clocks)) if len(clocks) == 1 else None)
    return cutoffs


def _anchor(text):
    # Only a dated header can set the reference. A second date in its
    # inline body is an action date and must not invalidate the header.
    header = compact(_SPLIT.split(text.strip(), 1)[0]).split(",", 1)[0]
    posted = _DATE.search(header)
    if not posted:
        return None
    prefix, suffix = header[:posted.start()], header[posted.end():]
    named = re.search(r"(?:通知|纪要|会议)(?:时间|日期|发出|发布|\()|今天是|基准日|发布于", prefix)
    labelled = re.match(r"(?:发出|发布|[)】]?(?:会议)?(?:通知|纪要)(?:[:)】]|$))", suffix)
    short_heading = len(header) <= 42 and header.endswith(("纪要", "通知")) and ":" not in suffix
    if named or labelled or short_heading:
        try:
            return date(*map(int, posted.groups()))
        except ValueError:
            raise ValueError("通知日期无效，请核对年月日。") from None


def _clauses(text):
    # compact() removes line breaks, so establish boundaries first.
    return [part for line in _SPLIT.split(text) for part in compact(line).split(",") if part]


def _identity(text, configured):
    # A clear statement may override a profile. Two different statements
    # need an explicit correction; a guess or denial is not an identity.
    stated = set()
    for clause in _clauses(text):
        if re.match(r"^(?:更正|纠正|改正)(?:一下)?[:]?($|我)", clause):
            stated.clear()
        mentions = _IDENTITY.findall(clause)
        if re.search(rf"我(?:不是|不在|不属于){GROUP}", clause):
            stated.clear()
            configured = ""
        if mentions:
            if re.search(r'如果|假如|假设|是否|可能|也许|还是|或者|[?吗「“"]', clause):
                return ""
            stated.update(key(group) for group in mentions)
    if len(stated) > 1:
        return ""
    return next(iter(stated), key(configured))


def _audience(body, group):
    """Resolve a single addressed group list, never an arbitrary set of mentions."""
    # The minutes in "19:30组会" are not a reference to team 30.
    body = re.sub(r"(?<!\d)(?:[01]?[0-9]|2[0-3]):[0-5][0-9](?=组会)", ":", body)
    names = list(_TO_GROUP.finditer(body))
    if not names:
        return None
    # "A 和 B" share a predicate. "A 转告 B" or two actions do not.
    if any(not _JOIN.fullmatch(body[a.end():b.start()]) for a, b in zip(names, names[1:])):
        return None, False
    members = frozenset(key(m[0]) for m in names)
    before, after = body[:names[0].start()], body[names[-1].end():]
    if len(names) > 1 and re.search(r"分别|任选|任意一|其中一|二选一|择一|之一|轮流", after):
        return None, False
    excepted = before.endswith(("除", "除了", "不含", "不包括"))
    # Only a preceding 除 licenses bare 外. 外出 is an activity.
    end = re.match(r"^(?:同学|成员)?(?:除外|以外|之外)", after)
    if excepted and not end:
        end = re.match(r"^(?:同学|成员)?外", after)
    if end or excepted:
        tail = after[end.end():] if end else after
        eligible = group and group not in members
        return frozenset() if eligible else None, not tail.strip(":")
    return members, False


def _scopes(text, group):
    # None means uncertain/excluded; an empty set means unrestricted.
    # "除第一组外，各组交图" is one qualified instruction. A subsequent
    # independent "各组" heading resets the section.
    inherited = frozenset()
    exception_heading = False
    result = []
    for clause in _clauses(text):
        body = _IDENTITY.sub("", clause)
        audience = _audience(body, group)
        if not group and _IDENTITY.search(clause):
            inherited = None
        elif audience is not None:
            inherited = audience[0]
        elif not exception_heading and (_ALL.match(body.split(":")[-1]) or _ALL.match(body)):
            inherited = frozenset()
        exception_heading = audience is not None and audience[1]
        result.append(inherited)
    return result


# Separate the field name from its value. A new subject may contain the
# same field, but cannot make an earlier, independent item tentative.
_TIME_FIELD = re.compile(
    r"(?:(?:这|本|该|此)(?:项|条|次)?(?:任务|安排|活动|通知|会议|改期)?的?)?"
    r"(?:但|不过)?(?:目前|当前|现阶段)?(?:具体|最终|确切|实际)?"
    r"(?:(?:截止|开始|结束|交付|提交|交稿|报名)?(?:时间|时刻|日期|期限)|截止日|截止(?=[:待未暂尚]))")
_TIME_VALUE = re.compile(
    r"^(?:目前|当前|正在|现阶段|暂|尚|仍|还|将|未|没|待|有待|需|须|未知|不|另|拟|视|随|等|"
    r"由|再|按|以|依|请等|详见|变动|取消|撤销|[?]|TBD|TBC)", re.I)
_FIXED = re.compile(
    r"^(?:目前|当前)?(?:仍然|仍|现|已经|已|保持)?(?:确认|明确|确定|敲定|不变|无变动|照旧|照常|"
    r"(?:按|以|依)原(?:定|计划|通知|安排|时间)|"
    r"(?:准时|定于|定在|改为|推迟至)?(?:\d|[一二三四五六七八九十两]|今|明|后天|大后天|"
    rf"(?:次日|翌日)(?={_WALL})|早上|上午|中午|下午|晚上|周|下周|星期|本周))")


def _time_detail(field):
    """True for a hold, False for a known value, None for a different subject."""
    if not field:
        return None
    tail = field.string[field.end():]
    value = re.sub(r"^:?(?:为|在|是)?", "", tail)
    if _FIXED.match(value):
        # A proposed clock value can still be qualified, e.g. 20:00(暂未敲定).
        return bool(_PENDING.search(value) or re.search(
            r"未|待核|待通知|不确定|另议|(?:需|须).*(?:确认|核实)|(?:确认|确定|敲定)(?:中|后|再)", value))
    # Unclear field values need clarification. A bare prefix followed by
    # another noun (时间管理讲座, 日期格式) starts a new subject instead.
    if (not value or tail.startswith((":", "为", "是", "在")) or "具体" in field[0]
            or _TIME_VALUE.match(value)):
        return True
    return None


def _held_clauses(text, status_scope=None):
    held = set()
    # Punctuation may end a sentence but does not sever a status-only
    # continuation. A new subject (including a group heading) resets scope.
    current = []
    for part in _clauses(text):
        timing = _time_detail(_TIME_FIELD.match(part))
        field = _time_field(part, current[0]) if current else None
        if timing is True or field is False or _STATUS.fullmatch(part) or _RETRACT.fullmatch(part):
            if current and status_scope is not None:
                status_scope.append({"item": current[0], "status": part})
            held.update(current)
            held.add(part)
        elif current and (timing is False or _DETAIL.match(part) or field
                          or (_SHIFT.search(current[0]) and _SHIFT_REMINDER.fullmatch(part))):
            current.append(part)
            if _PENDING.search(part):
                held.update(current)
        else:
            current = [part]
        # A field inside an action applies to that action alone.
        if _PENDING.search(part) or any(_time_detail(m) is True for m in _TIME_FIELD.finditer(part, 1)):
            held.add(part)
    return held


def _calendar_days(target, reference):
    expected = set()
    # 19:00-20:00 contains "00-20", which is not a month and day.
    for m in _MONTH_DAY.finditer(_INTERVAL.sub(" ", target)):
        year, relative, month, day = m.groups()
        month, day = int(month), int(day)
        if year:
            y = int(year)
        elif relative:
            y = reference.year + {"今年": 0, "明年": 1, "去年": -1}[relative]
        elif (month, day) >= (reference.month, reference.day):
            y = reference.year
        elif reference.month - month >= 6:
            y = reference.year + 1
        else:
            raise ValueError("请明确已经过去的月日所属年份。")
        expected.add(date(y, month, day).isoformat())
    return expected


def _timed_clauses(sentences):
    """Bind only standalone time fields to the preceding subject, never another task or note."""
    groups = []
    for sentence in sentences:
        part = _event_part(sentence)
        if not part:
            continue
        if groups and (_time_field(part, groups[-1][0])
                       or _clock_continuation(part, groups[-1][0], len(groups[-1]) > 1)):
            groups[-1].append(part)
        else:
            groups.append([part])
    return ["。".join(group) for group in groups]


_AGENDA_DAY = r"(?:[0-9]{4}年)?[0-9]{1,2}月[0-9]{1,2}[日号]"
_AGENDA_ROW = re.compile(rf"{_AGENDA_DAY}{_INTERVAL.pattern}(?P<label>[a-zA-Z一-龥]{{2,40}})")
_AGENDA_TASK = re.compile(
    rf"(?:另(?:外)?)?请?(?:务必)?[在于]?{_AGENDA_DAY}{_WALL}前?"
    r"(提交|上交|交付|上传|交(?!付))(?P<label>[a-zA-Z一-龥]{2,40})")
# Do not promote a choice, condition or negative instruction to an event
# just because the model repeated it as a title. Keep ordinary names like 设备调试.
_ROW_QUALIFIER = re.compile(
    r"[另暂或撤未不仅只拟若吗]|待[定确]|[备候]选|候补|选择|[选择]一|其一|可能|如果|是否|无[需须]|"
    r"取消|作废|废止|改[期天]|调整|更正|推迟|延期|延后|"
    r"结束|散会|收尾|离场|为止|截止|持续|提醒|备注|说明|通知|时间|日期")
_ATTACHED_STATUS = {"时间待定", "暂定", "撤回上一条", "取消上一条"}


def _agenda_deadline(row):
    match = _AGENDA_TASK.fullmatch(row)
    return match if match and not _ROW_QUALIFIER.search(match["label"]) else None


def _agenda_rows(text, sentences, changes):
    """Match event rows and independent deadlines. None means ordinary text."""
    # _clauses preserves a trailing question mark. Count the row before
    # withholding the whole question, even when it ends the second interval.
    matches = [_AGENDA_ROW.fullmatch(row.rstrip("?？")) for row in sentences]
    if sum(m is not None for m in matches) < 2:
        return None, {}
    original = [raw.strip() for line in _SPLIT.split(text)
                for raw in re.split("[,，]", line) if raw.strip()]
    if re.search("[?？]", text) or [compact(s) for s in original] != sentences:
        return {}, {}
    tasks = [compact(c["title"]).casefold() for c in changes if c.get("action") == "add"
             and c.get("type") == "task" and isinstance(c.get("title"), str)]
    return (_agenda_events(sentences, matches, original, changes),
            _agenda_task_rows(sentences, matches, original, tasks) if tasks else {})


def _agenda_events(sentences, matches, original, changes):
    names = [compact(c["title"]) for c in changes if c.get("action") == "add" and c.get("type") == "event"
             and isinstance(c.get("title"), str) and not c.get("all_day")]
    rows, optional = {}, set()
    for i, (row, match) in enumerate(zip(sentences, matches)):
        if not match:
            # A model may already have left out the preceding held event.
            # If proposed anyway it still goes through the normal status check.
            if i and matches[i - 1] and row in _ATTACHED_STATUS:
                optional.add(matches[i - 1]["label"])
                continue
            if _agenda_deadline(row):
                continue
            return {}  # Never discard an extra instruction such as "两场二选一".
        label = match["label"]
        if (_ROW_QUALIFIER.search(label) or _TO_GROUP.search(label)
                or re.search(MOVE, label) or any(label in t or t in label for t in rows)):
            return {}
        rows[label] = i, original[i]
    proposed = set(names)
    required = rows.keys() - optional
    if len(proposed) != len(names) or not (required <= proposed <= rows.keys()):
        return {}
    return rows


def _wall_minutes(label, hour, minute):
    value, rest = int(hour), int(minute)
    if value > 23 or rest > 59:
        raise ValueError
    if label in ("下午", "晚上") and 1 <= value < 12:
        value += 12
    if label == "凌晨" and value == 12:
        value = 0
    return 60 * value + rest


def _agenda_task_rows(sentences, matches, original, proposed):
    """New tasks in a list of intervals need a separate, uniquely named deadline."""
    tasks = {}
    for i, row in enumerate(sentences):
        if matches[i] or row == "两场二选一" or (i and matches[i - 1] and row in _ATTACHED_STATUS):
            continue
        match = _agenda_deadline(row)
        if not match:
            return {}  # A separate instruction can also cancel the submission.
        period, hour, minute, verb, label = match.groups()
        try:
            at = _wall_minutes(period, hour, minute)
            deadline = i, original[i], f"{at // 60:02}:{at % 60:02}"
        except ValueError:
            deadline = None
        for name in (label.casefold(), (verb + label).casefold()):
            tasks[name] = None if name in tasks else deadline
    # "报告" and "提交报告" may describe the same deadline. Never offer it twice.
    counts = Counter(tasks.get(name) for name in proposed)
    return {name: item for name, item in tasks.items() if item and counts[item] == 1}


def _explicit_span(text):
    return (any(pattern.search(text) for pattern in (_INTERVAL, _FINISH, _LENGTH))
            or len(_EXPLICIT_CLOCK.findall(text)) > 1)


def _matches_interval(target, change, reference):
    """Check every explicit constraint against the same Beijing start and elapsed minutes."""
    target = _HOUR_RANGE.sub(r"\1:00\2\3:00", target)
    spans = list(_INTERVAL.finditer(target))
    rest = _INTERVAL.sub(" ", target)
    endings = list(_FINISH.finditer(rest))
    lengths = _LENGTH.findall(rest)
    # Deduct every bound endpoint before considering an implied duration.
    # The remaining clock budget is one start, or zero for an inline range.
    remaining = _FINISH.sub(" ", rest)
    unbound = _EXPLICIT_CLOCK.findall(remaining)
    if len(spans) + len(unbound) > 1:
        return False
    if not (spans or endings or lengths):
        return True
    if len(spans) > 1 or len(endings) > 1 or len(lengths) > 1:
        return False

    clocks = re.findall(_WALL, remaining)
    if len(spans) + len(clocks) != 1:
        return False
    period, h, m = spans[0].groups()[:3] if spans else clocks[0]
    try:
        start = _wall_minutes(period, h, m)
        day = date.fromisoformat(str(change["start"])[:10])
        if change["start"] != f"{day} {start // 60:02}:{start % 60:02}":
            return False
        expected = set()
        if lengths:
            hours, extra, count = lengths[0]
            expected.add((30 if hours == "半" else 60 * int(hours or 0)) + int(extra or count or 0))
        finishes = [spans[0].groups()[3:]] if spans else []
        if endings:
            field = endings[0][0]
            marker = _END_DAY.search(field)
            finishes.append((marker[0] if marker else None, *re.search(_WALL, field).groups()))
        for marker, end_period, eh, em in finishes:
            if not end_period and not marker and period in ("下午", "晚上") and int(eh) >= int(h):
                end_period = period
            end = _wall_minutes(end_period, eh, em)
            if not marker:
                offset = int(end < start)
            elif marker in ("次日", "翌日"):
                offset = 1
            elif marker in _DAYS:
                offset = (reference - day).days + _DAYS[marker]
            else:
                last, = _calendar_days(marker, day)
                offset = (date.fromisoformat(last) - day).days
            expected.add(end - start + 1440 * offset)
        if len(expected) != 1 or min(expected) <= 0:
            return False
        days, end = divmod(start + expected.pop(), 1440)
        finish = day + timedelta(days=days)
    except (ValueError, OverflowError):
        return False
    return change.get("end") == f"{finish} {end // 60:02}:{end % 60:02}"


def _unique_origin(original, events, text):
    same = [e for e in events if compact(e["title"]) == compact(original["title"])
            and e.get("type", "event") == original.get("type", "event")]
    if len(same) < 2:
        return True
    # A destination alone cannot select the source of a move.
    source = re.split(MOVE, text, maxsplit=1)[0]
    matches = []
    for event in same:
        if event["all_day"]:
            return False
        moment = as_dt(event["start"])
        month_day = rf"(?<!\d)0?{moment.month}[月/-]0?{moment.day}(?!\d)"
        if re.search(month_day, source):
            matches.append((event, moment))
    if len(matches) > 1:
        matches = [(e, d) for e, d in matches if re.search(rf"(?<!\d)0?{d.hour}:{d.minute:02d}", source)]
    return len(matches) == 1 and matches[0][0]["uid"] == original["uid"]


class NoticeReview:
    rules = """
通知日期优先于接收日期。notice_date 是通知基准，relative_dates 是本地计算的确切日期，不能从原安排日再加天数。
跨月优先一次查询覆盖所有日期的连续区间；多个工具结果使用相同的 ref 编号体系。仅补充场次时沿用原纪要的年份。
忽略或撤销上一条，或时间待确认时，不为被撤销或未确定的部分生成变更。status_scope 每对 item 和 status 是原文中相邻的事项和状态。独立状态只暂缓所指的 item，不能一并暂缓前后其他事项。其余每条明确的独立事项仍需逐一核对。
同名事项必须指明原场次才可改期，不能用目标时间代替原场次。source 只逐字引用该事项所在完整分句，保留原标点和时间格式，不要拼接其他事项、状态行或操作指令。
all_groups 标记明确面向所有组的独立原句。逐项与查询结果核对，已存在的不再新增，缺少的明确提交项需单独预览。
下班前、放学前和收工前没有默认时刻。对 missing_cutoff 中的事项先追问具体几点，其他已确定事项仍须预览。该项的提醒随它暂缓，不转给其他日程。时长不等于提前量。
cutoff_reply 只补充上一条未定截止。时刻为空要问清上下午，不做变更。时刻已明确先查原件，沿用原通知日期和提醒，不重做其他安排。
"""

    def __init__(self, text, history, today, group=""):
        self.request = text
        self.text = compact(text)
        self.group = _identity(text, group)
        self.posted = anchor = _anchor(text)
        self.previous_moves = []
        if not anchor and history and _FOLLOWUP.search(self.text) and not _DATE.search(self.text):
            anchor = _anchor(history[-1]["user"])
            previous = history[-1]["user"]
            held = _held_clauses(previous)
            self.previous_moves = [re.split(MOVE, part, maxsplit=1)[-1] for part in _timed_clauses(_clauses(previous))
                                   if re.search(MOVE, part) and part.split("。", 1)[0] not in held]
        reference = anchor or today
        self.reference = reference
        self.hints = {}
        if anchor:
            self.hints["notice_date"] = anchor.isoformat()
        self.relative = {key: (reference + timedelta(days=_DAYS[key])).isoformat()
                         for key in _RELATIVE.findall(self.text)}
        if self.relative:
            self.hints["relative_dates"] = self.relative
        self.sentences = _clauses(text)
        self.timed = _timed_clauses(self.sentences)
        self.scopes = _scopes(text, self.group)
        status_scope = []
        self.held = _held_clauses(text, status_scope)
        self.denied = {s for s in self.sentences if _NO_ACTION.search(s)}
        self.cutoffs = _cutoffs(self.sentences, self.posted)
        self.missing = [i for i, (_, clock) in self.cutoffs.items() if clock is None]
        self.owners, self.reminders = _reminder_scopes(self.sentences) if self.cutoffs else ([], {})
        # Keep the pending question and the proof needed for a fresh item
        # independent. Neither a new date nor residual text proves a target.
        self.require_subject = False
        self.reply = self._cutoff_reply(history, today, group)
        if self.reply:
            self.hints["cutoff_reply"] = self.reply
        if status_scope:
            self.hints["status_scope"] = status_scope
        self.cancelled = {m[1] for s in self.sentences for m in _CANCEL_MOVE.finditer(s)}
        for index, sentence in enumerate(self.sentences):
            if _RETRACT.search(sentence):
                self.held.add(sentence)
                if index:
                    previous = index - 1
                    while previous and _TIME_PART.fullmatch(self.sentences[previous]):
                        self.held.add(self.sentences[previous])
                        previous -= 1
                    self.held.add(self.sentences[previous])
                    if self.owners and self.owners[index - 1] in self.cutoffs:
                        self.held.add(self.sentences[self.owners[index - 1]])
        self.relevant = [i for i in self.missing if self.scopes[i] is not None
                         and (not self.scopes[i] or self.group in self.scopes[i])
                         and self.sentences[i] not in self.denied | self.held]
        if self.relevant:
            self.hints["missing_cutoff"] = []
            for i in self.relevant:
                item = self.sentences[i]
                alerts = [v for v in self.reminders.get(i, []) if not item.endswith(v)]
                self.hints["missing_cutoff"].append("，".join([item, *alerts]))
        common = [s for s, scope in zip(self.sentences, self.scopes)
                  if scope == frozenset() and _ALL.match(s) and s not in self.held and s not in self.denied]
        if common:
            self.hints["all_groups"] = common

    def _cutoff_reply(self, history, today, group):
        if not history or self.posted:
            return None
        if self.cutoffs and not _time_only(self.text):
            return None
        # Only the last user message can open a cutoff, with one exception:
        # an immediately preceding ambiguous clock may be clarified once.
        source = history[-1]["user"]
        last = compact(source)
        prior = None
        if not _SHIFT.search(last):
            if len(history) < 2 or _independent_request(last):
                return None
            source = history[-2]["user"]
            prior = _CLOCK_REPLY.fullmatch(last)
            previous = compact(source)
            was_cutoff = _SHIFT.search(previous)
            if not was_cutoff or not prior or _reply_time(prior):
                # A repeated clock cannot revive a finished/cancelled request.
                # Never use an older task as the target of a new instruction.
                only_times = _time_only(last) and _CLOCK_REPLY.fullmatch(previous)
                if was_cutoff or only_times:
                    if _time_only(self.text):
                        return {"question": "请完整说明本次任务名称、日期和截止时刻。"}
                    self.require_subject = True
                return None
        notice = NoticeReview(source, [], today, group)
        if not notice.missing:
            return None
        if _independent_request(self.text):
            self.require_subject = True
            return None
        if not notice.relevant:
            return {"question": "请核对这项安排是否适用并重新指定。"}
        if len(notice.relevant) != 1:
            return {"question": "请说明具体是哪一项及其截止日期。"}
        i, = notice.relevant
        item, scope = notice.sentences[i], notice.scopes[i]
        reply = _CLOCK_REPLY.fullmatch(self.text)
        period = re.fullmatch(r"(?:是)?(上午|下午|早上|晚上|中午)([?吗]*)[。!]?", self.text)
        if period and prior and not prior[1] and not period[2]:
            reply = _CLOCK_REPLY.fullmatch(period[1] + re.sub(r"^(?:是|就|改成|定在)", "", last))
        clock = _reply_time(reply) if reply else None
        if clock is None:
            return {"question": "请确认是上午还是下午，并说明具体几点。"}
        try:
            body = _deadline_body(item, i == 0 and notice.posted)
            days = _calendar_days(body, notice.reference)
            days.update(notice.relative[w] for w in _RELATIVE.findall(body))
        except ValueError:
            days = set()
        if len(days) != 1:
            return {"question": "请明确这项安排的截止日期。"}
        name = _cutoff_label(body, scope)
        if not name:
            return {"question": "请明确要设置截止的任务名称。"}
        result = {"item": item, "name": name, "deadline": next(iter(days)) + " " + clock}
        if i in notice.reminders:
            minutes = {_cutoff_minutes(v) for v in notice.reminders[i]}
            if len(minutes) != 1 or None in minutes:
                return {"question": "请明确这项任务应提前多久提醒。"}
            result["reminder_minutes"] = minutes.pop()
        return result

    def _source_indexes(self, change):
        source = change.get("source")
        source = compact(source) if isinstance(source, str) else ""
        fragments = _clauses(change["source"]) if source and source in self.text else []
        if self.cutoffs and len(fragments) > 1:
            # Consecutive source clauses must match together. The same
            # reminder wording elsewhere does not identify the same item.
            size = len(fragments)
            return sorted({j for i in range(len(self.sentences) - size + 1)
                           if all(f in self.sentences[i+k] for k, f in enumerate(fragments))
                           for j in range(i, i+size)})
        return [i for i, s in enumerate(self.sentences) if any(f in s for f in fragments)]

    def _check_reminder(self, change, events, indexes):
        if not self.reminders or change.get("action") not in ("add", "move"):
            return change, None
        owners = {self.owners[i] for i in indexes}
        if len(owners) != 1 or not owners.intersection(indexes):
            return change, "请分别说明每项安排的提醒时间。"
        owner = owners.pop()
        if owner not in self.reminders:
            # The only explicit offsets belong to other items. Omit a
            # spurious override and preserve stored alerts or app defaults.
            if self.missing and "reminder_minutes" in change:
                change = change.copy()
                del change["reminder_minutes"]
            return change, None
        offsets = {_cutoff_minutes(s) for s in self.reminders[owner]}
        ref = change.get("ref")
        if change["action"] == "move" and type(ref) is int and 0 <= ref < len(events):
            default = events[ref].get("reminder_minutes")
        else:
            default = 60 if change.get("type") == "task" else 15
        value = change.get("reminder_minutes", default)
        if type(value) is not int or offsets != {value}:
            return change, "提醒提前量与本项原文不符，请逐项核对。"
        return change, None

    def _event_target(self, item, moving):
        # Use the original name for moves. "提交答辩PPT" is not evidence
        # about a rescheduled "答辩", even if the model quotes both.
        name = compact(item["title"]) if isinstance(item.get("title"), str) else ""
        named = [s for s in self.timed if name and name in s]
        if moving:
            moves = [s for s in self.timed if re.search(MOVE, s)]
            named = [s for s in named if s in moves] or named
            if not named and len(moves) == 1:
                named = moves
        held = any(s.split("。", 1)[0] in self.held for s in named)
        if self.posted and named and named[0] == self.timed[0]:
            named[0] = named[0][_DATE.search(named[0]).end():]
        return "。".join(re.split(MOVE, s, maxsplit=1)[-1] for s in named), held

    def _reason(self, change, events, calendar, indexes=None, agenda_row=None):
        ref = change.get("ref")
        original = events[ref] if type(ref) is int and 0 <= ref < len(events) else None
        if indexes is None:
            indexes = self._source_indexes(change)
        sentences = [self.sentences[i] for i in indexes]
        if self.require_subject:
            target = change if change.get("action") == "add" else original
            if change.get("source") and not indexes:
                return "候选来源与本轮原文不符，请重新指定。"
            if not target or not _names_subject(self.text, target.get("title")):
                return "本轮没有明确对应的事项名称，请写明要处理的事项和日期。"
        if self.reply:
            if "question" in self.reply:
                return self.reply["question"]
            if (change.get("action") not in ("add", "move")
                    or change.get("start") != self.reply["deadline"]):
                return "候选与刚确认的截止时间不符，请重新核对。"
            # The model's proposed title is ignored by a move. Inspect the
            # actual calendar record before accepting a reference.
            target = original if change["action"] == "move" else change
            if (not target or target.get("type") != "task"
                    or _cutoff_name(target.get("title")) != self.reply["name"]):
                return "无法对应原任务，请用完整任务名称和截止时间重新指定。"
            default = original.get("reminder_minutes") if original else 60
            if ("reminder_minutes" in self.reply and
                    change.get("reminder_minutes", default) != self.reply["reminder_minutes"]):
                return "候选提醒与原任务的提前时间不符，请重新核对。"
        if self.held and (not sentences or self.held.intersection(sentences)):
            return "有事项已撤回或时间未定，请核对后重新指定。"
        if change.get("action") in ("move", "add"):
            if self.denied and (not sentences or self.denied.intersection(sentences)):
                return "原文未要求执行该项，请先核对。"
            scopes = [self.scopes[i] for i in indexes]
            restricted = any(scope != frozenset() for scope in self.scopes)
            if (restricted and not scopes) or any(
                    scope is None or (scope and self.group not in scope) for scope in scopes):
                return "请核对这条通知适用的组别。"
            for i, (word, clock) in self.cutoffs.items():
                if not indexes or any(self.owners[j] == i for j in indexes):
                    if not clock:
                        return f"请确认{word}的具体时刻（上午或下午几点），再设置截止和提醒。"
                    if "start" in change and str(change["start"])[11:] != clock:
                        return f"候选时刻与{word}时间不符，请核对。"
        if original and change.get("action") == "move":
            if "start" not in change and original.get("type", "event") == "event":
                destination, _ = self._event_target(original, True)
                if "end" in change or _explicit_span(destination):
                    return "请同时提供日程的开始和结束时间。"
            if any(compact(original["title"]).endswith(name) for name in self.cancelled):
                return "这项改期已取消，请保留原安排。"
            if not _unique_origin(original, calendar, "".join(sentences) or self.text):
                return "存在同名事项，请说明原场次的日期和时间。"
        if "start" in change and change.get("action") in ("move", "add"):
            selected = indexes or list(range(len(self.sentences)))
            parts = [self.sentences[i] for i in selected]
            # For "跑步，明天20:00" the proposal may quote just "跑步".
            # Use the full request if the quoted part omits its date.
            if self.require_subject and not any(_RELATIVE.search(p) or _MONTH_DAY.search(p) for p in parts):
                parts = self.sentences[:]
            if self.posted and 0 in selected:
                # Keep any inline deadline after the header's own date.
                parts[0] = parts[0][_DATE.search(parts[0]).end():]
            target = re.split(MOVE, "。".join(parts))[-1]
            item = original if original is not None else change
            event = item.get("type", "event") == "event"
            destination = ""
            if event:
                if agenda_row is None:
                    destination, held = self._event_target(item, original is not None)
                else:
                    destination = self.sentences[agenda_row]
                    held = destination in self.held
                if held:
                    return "有事项已撤回或时间未定，请核对后重新指定。"
                # A short excerpt can omit the start. A long one can include
                # another event's date. Prefer the named destination in both cases.
                if (_MONTH_DAY.search(destination) or _RELATIVE.search(destination)) and (
                        _explicit_span(destination) or re.search(MOVE, self.text) or _EXPLICIT_CLOCK.search(destination)):
                    target = destination
            # A follow-up can identify the old occurrence without restating the
            # requested destination. Only reuse a single preceding move.
            if (original and self.previous_moves and not re.search(MOVE, self.text)
                    and _MONTH_DAY.search(target) and _FOLLOWUP.search(self.text)):
                if len(self.previous_moves) != 1:
                    return "请明确本次改期的原场次和目标日期。"
                origin = as_dt(original["start"]).date()
                try:
                    if _calendar_days(target, origin) != {origin.isoformat()}:
                        return "所选原场次与补充日期不符，请核对。"
                except ValueError:
                    return "请补充原场次的完整日期。"
                target = destination = self.previous_moves[0]
            # The explicit finish date is checked against the end, not
            # against the start or the model's choice of excerpt.
            interval_target = destination or target
            if event:
                target = _FINISH.sub(" ", target)
            days = {(self.reference + timedelta(days=_DAYS[word])).isoformat()
                    for word in _RELATIVE.findall(target)}
            try:
                exact = _calendar_days(target, self.reference)
            except ValueError:
                return "请核对通知中的日期及所属年份。"
            if len(days | exact) > 1:
                return "候选涉及多个可能日期，请明确具体场次。"
            if exact and str(change["start"])[:10] not in exact:
                return "日期与通知不符，请核对 " + "、".join(sorted(exact)) + "。"
            if days and str(change["start"])[:10] not in days:
                return "相对日期与通知基准不符，请核对 " + "、".join(sorted(days)) + "。"
            if event and not _matches_interval(interval_target, change, self.reference):
                return "候选起止时间与通知不符或存在多个时段，请核对。"

    def checked(self, changes, events, calendar, notes):
        if self.reply:
            if "question" in self.reply:
                return [], self.reply["question"]
            if sum(c.get("start") == self.reply["deadline"] for c in changes) > 1:
                return [], "一个时刻不能确定多项变更，请逐项说明。"
        allowed, reasons = [], []
        detached = False
        agenda, task_rows = _agenda_rows(self.request, self.sentences, changes)
        for change in changes:
            row = None
            if agenda is not None and change.get("action") == "add" and change.get("type") == "event":
                title = change.get("title")
                match = agenda.get(compact(title)) if isinstance(title, str) else None
                if match is None or change.get("all_day"):
                    reason = "多项日程无法逐一对应，请核对场次和日期。"
                    if reason not in reasons:
                        reasons.append(reason)
                    continue
                row, source = match
                change = dict(change, source=source)
            elif agenda is not None and change.get("action") == "add" and change.get("type") == "task":
                # The model can mislabel a held event as a point-in-time task.
                # Only the original deadline can authorize it, even if no events were proposed.
                title = change.get("title")
                task = task_rows.get(compact(title).casefold()) if isinstance(title, str) else None
                if (not task or change.get("all_day") or change.get("completed")
                        or change.get("start") != change.get("end")
                        or str(change.get("start"))[11:] != task[2]):
                    reason = "多场日程中的任务缺少对应的独立截止时间，请核对。"
                    if reason not in reasons:
                        reasons.append(reason)
                    continue
                row, source, _ = task
                change = dict(change, source=source)
            indexes = self._source_indexes(change) if row is None else [row]
            reason = self._reason(change, events, calendar, indexes, row)
            if not reason:
                checked, reason = self._check_reminder(change, events, indexes)
                detached |= checked is not change
                change = checked
            if reason:
                if reason not in reasons:
                    reasons.append(reason)
            else:
                allowed.append(change)
        if not reasons and not self.relevant and not (self.reply and allowed):
            notes = preview_text(notes, candidates=bool(allowed), request=self.request)
        if reasons:
            notes = f"已暂缓 {len(changes)-len(allowed)} 项。" + "".join(reasons)
        # Build the status from local evidence before it reaches either the
        # conversation store or the UI. A preview cannot be a write receipt.
        if self.relevant:
            words = "、".join(dict.fromkeys(self.cutoffs[i][0] for i in self.relevant))
            if not reasons:
                notes = ""
            if "请确认" + words not in notes:
                notes += f"请确认{words}的具体时刻（上午或下午几点）。"
        if detached:
            notes += "该项提醒已暂缓，其他安排保留原提醒或使用默认值。"
        if allowed and self.reply:
            notes = f"候选截止时间为 {self.reply['deadline']}，请核对事项和提醒。"
        return allowed, notes
