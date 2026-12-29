"""Read the event subset used by the calendar import service."""

from __future__ import annotations

import re
from datetime import date, datetime, timedelta, timezone
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError


class IcsError(ValueError):
    """The calendar cannot be imported without losing information."""


def _content_line(line: str) -> tuple[str, dict[str, str], str]:
    quoted = False
    separator = -1
    for index, character in enumerate(line):
        if character == '"':
            quoted = not quoted
        elif character == ':' and not quoted:
            separator = index
            break
    if separator < 1 or quoted:
        raise IcsError("日历文件包含无效的内容行")
    header, value = line[:separator], line[separator + 1:]
    parts = re.split(r';(?=(?:[^"]*"[^"]*")*[^"]*$)', header)
    name = parts[0].upper()
    params = {}
    for part in parts[1:]:
        if '=' not in part:
            raise IcsError("日历属性参数无效")
        key, parameter = part.split('=', 1)
        key = key.upper()
        if not key or key in params:
            raise IcsError("日历属性参数重复或为空")
        params[key] = parameter.strip('"')
    return name, params, value


def _unescape(value: str) -> str:
    def replace(match: re.Match[str]) -> str:
        character = match.group(1)
        if character in ('n', 'N'):
            return '\n'
        if character in ('\\', ',', ';'):
            return character
        raise IcsError("日历文本包含无效的转义字符")

    if value.endswith('\\'):
        raise IcsError("日历文本包含无效的转义字符")
    return re.sub(r'\\(.)', replace, value)


def _one(properties: list[tuple[str, dict[str, str], str]], name: str,
         required: bool = True) -> tuple[dict[str, str], str] | None:
    values = [(params, value) for key, params, value in properties if key == name]
    if len(values) > 1 or (required and not values):
        raise IcsError(f"日程的 {name} 属性缺失或重复")
    return values[0] if values else None


def _offset(value: str) -> timezone:
    match = re.fullmatch(r'([+-])(\d{2})(\d{2})(\d{2})?', value)
    if not match:
        raise IcsError("时区偏移无效")
    hours, minutes, seconds = (int(part or 0) for part in match.groups()[1:])
    if hours > 23 or minutes > 59 or seconds > 59:
        raise IcsError("时区偏移无效")
    offset = timedelta(hours=hours, minutes=minutes, seconds=seconds)
    if match.group(1) == '-':
        offset = -offset
    return timezone(offset)


def _fixed_timezone(component: dict) -> tuple[str, timezone]:
    tzid_entry = _one(component['properties'], 'TZID')
    assert tzid_entry is not None
    tzid = tzid_entry[1]
    children = component['children']
    if not tzid or len(children) != 1 or children[0]['name'] != 'STANDARD':
        raise IcsError(f"不支持时区 {tzid} 的转换规则")
    properties = children[0]['properties']
    if children[0]['children'] or any(name in ('RRULE', 'RDATE', 'EXDATE') for name, _, _ in properties):
        raise IcsError(f"不支持时区 {tzid} 的转换规则")
    from_entry = _one(properties, 'TZOFFSETFROM')
    to_entry = _one(properties, 'TZOFFSETTO')
    assert from_entry is not None and to_entry is not None
    original = _offset(from_entry[1])
    result = _offset(to_entry[1])
    if original.utcoffset(None) != result.utcoffset(None):
        raise IcsError(f"不支持时区 {tzid} 的转换规则")
    return tzid, result


def _parse_temporal(entry: tuple[dict[str, str], str], zones: dict[str, timezone]):
    params, value = entry
    value_type = params.get('VALUE', 'DATE-TIME').upper()
    try:
        if value_type == 'DATE':
            if 'TZID' in params or not re.fullmatch(r'\d{8}', value):
                raise ValueError
            return datetime.strptime(value, '%Y%m%d').date()
        if value_type != 'DATE-TIME' or not re.fullmatch(r'\d{8}T\d{6}Z?', value):
            raise ValueError
        is_utc = value.endswith('Z')
        parsed = datetime.strptime(value.rstrip('Z'), '%Y%m%dT%H%M%S')
        tzid = params.get('TZID')
        if is_utc:
            if tzid:
                raise ValueError
            zone = timezone.utc
        elif tzid:
            zone = zones.get(tzid)
            if zone is None:
                try:
                    zone = ZoneInfo(tzid)
                except (ZoneInfoNotFoundError, ValueError):
                    raise IcsError(f"无法识别时区 {tzid}") from None
        else:
            raise IcsError("日程时间缺少时区")
        localized = parsed.replace(tzinfo=zone)
        if isinstance(zone, ZoneInfo):
            alternative = parsed.replace(tzinfo=zone, fold=1)
            if (localized.utcoffset() != alternative.utcoffset()
                    or localized.astimezone(timezone.utc).astimezone(zone).replace(tzinfo=None) != parsed):
                raise IcsError(f"日程时间处于时区切换期间：{value}")
        return localized.astimezone(timezone.utc)
    except ValueError as exc:
        if isinstance(exc, IcsError):
            raise
        raise IcsError(f"日程日期或时间无效：{value}") from None


def _format_temporal(value: date | datetime) -> str:
    if isinstance(value, datetime):
        return value.isoformat(timespec='seconds').replace('+00:00', 'Z')
    return value.isoformat()


def parse_ics(data: bytes) -> list[dict]:
    """Parse an iCalendar file into events, rejecting unsupported data atomically."""
    try:
        contents = data.decode('utf-8-sig')
    except UnicodeDecodeError:
        raise IcsError("日历文件不是有效的 UTF-8") from None
    physical_lines = contents.splitlines()
    lines = []
    for line in physical_lines:
        if line.startswith((' ', '\t')):
            if not lines:
                raise IcsError("日历文件包含无效的折行")
            lines[-1] += line[1:]
        elif line:
            lines.append(line)

    stack = []
    root = None
    for line in lines:
        name, params, value = _content_line(line)
        if name == 'BEGIN':
            component = {'name': value.upper(), 'properties': [], 'children': []}
            if stack:
                stack[-1]['children'].append(component)
            elif root is None:
                root = component
            else:
                raise IcsError("日历文件包含多个顶层组件")
            stack.append(component)
        elif name == 'END':
            if not stack or stack[-1]['name'] != value.upper():
                raise IcsError("日历组件的开始和结束不匹配")
            stack.pop()
        elif not stack:
            raise IcsError("日历属性位于日历组件外")
        else:
            stack[-1]['properties'].append((name, params, value))
    if stack or root is None or root['name'] != 'VCALENDAR':
        raise IcsError("日历文件缺少完整的 VCALENDAR")
    version = _one(root['properties'], 'VERSION')
    if version is None or version[1] != '2.0':
        raise IcsError("仅支持 iCalendar 2.0")

    zones = {}
    for component in root['children']:
        if component['name'] == 'VTIMEZONE':
            tzid, zone = _fixed_timezone(component)
            if tzid in zones:
                raise IcsError(f"时区 {tzid} 定义重复")
            zones[tzid] = zone

    events = []
    seen = set()
    for component in root['children']:
        if component['name'] != 'VEVENT':
            continue
        properties = component['properties']
        if any(name in ('RRULE', 'RDATE', 'EXDATE', 'RECURRENCE-ID') for name, _, _ in properties):
            raise IcsError("暂不支持重复日程")
        uid_entry = _one(properties, 'UID')
        title_entry = _one(properties, 'SUMMARY')
        start_entry = _one(properties, 'DTSTART')
        end_entry = _one(properties, 'DTEND', required=False)
        assert uid_entry is not None and title_entry is not None and start_entry is not None
        uid = _unescape(uid_entry[1]).strip()
        title = _unescape(title_entry[1])
        if not uid or not title.strip():
            raise IcsError("日程 UID 或标题为空")
        if uid in seen:
            raise IcsError(f"日程 UID 重复：{uid}")
        seen.add(uid)
        start = _parse_temporal(start_entry, zones)
        if end_entry is None:
            if _one(properties, 'DURATION', required=False) is not None:
                raise IcsError("暂不支持 DURATION 日程时长")
            end = start + timedelta(days=1) if not isinstance(start, datetime) else start
        else:
            if _one(properties, 'DURATION', required=False) is not None:
                raise IcsError("日程不能同时指定 DTEND 和 DURATION")
            end = _parse_temporal(end_entry, zones)
            if isinstance(start, datetime) != isinstance(end, datetime) or end <= start:
                raise IcsError("日程结束时间必须晚于开始时间，且类型一致")
        events.append({'uid': uid, 'title': title, 'all_day': not isinstance(start, datetime),
                       'start': _format_temporal(start), 'end': _format_temporal(end)})
    if not events:
        raise IcsError("日历文件没有可导入的日程")
    return events
