"""Structured, user-confirmed changes against a shared calendar."""

import copy
import re
import secrets
import threading
from collections import OrderedDict
from datetime import datetime, timedelta, timezone

from pace.engine import conflicts
from pace.store import Conflict


class AgentTools:
    def __init__(self, calendar):
        self.calendar = calendar
        self.pending = OrderedDict()
        self.receipts = OrderedDict()
        self.lock = threading.RLock()

    def list_items(self, start=None, end=None):
        state = self.calendar.get()
        result = {k: copy.deepcopy(state[k]) for k in ('events', 'revision', 'skipped', 'calendar_id') if k in state}
        if (start is None) != (end is None):
            raise ValueError('请同时提供查询起止时间')
        if start is not None:
            def parse(value):
                if not isinstance(value, str) or not re.fullmatch(r'\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ', value):
                    raise ValueError('时间须使用 UTC 格式')
                return datetime.strptime(value, '%Y-%m-%dT%H:%M:%SZ').replace(tzinfo=timezone.utc)
            left, right = parse(start), parse(end)
            if left >= right:
                raise ValueError('查询结束时间必须晚于开始时间')
            def matches(event):
                if event['all_day']:
                    zone = timezone(timedelta(hours=8))
                    a = datetime.fromisoformat(event['start']).replace(tzinfo=zone)
                    b = datetime.fromisoformat(event['end']).replace(tzinfo=zone)
                else:
                    a, b = parse(event['start']), parse(event['end'])
                return left <= a < right if a == b else a < right and b > left
            result['events'] = [event for event in result['events'] if matches(event)]
        return result

    def preview_changes(self, revision, changes):
        with self.lock:
            state = self.list_items()
            if state['revision'] != revision:
                raise Conflict('日历已变化，请重新核对')
            if state.get('skipped'):
                raise ValueError('存在暂不支持的日程，请先核对')
            if not isinstance(changes, list) or not changes or len(changes) > 40:
                raise ValueError('请提供 1 至 40 项变更')
            current = {e['uid']: e for e in state['events']}
            projected = copy.deepcopy(current)
            rows = []
            touched = set()
            for item in changes:
                if not isinstance(item, dict) or set(item) - {'action', 'title', 'start', 'end', 'source', 'uid', 'type', 'completed', 'reminder_minutes'}:
                    raise ValueError('变更字段无效')
                action = item.get('action')
                if action not in ('add', 'move') or any(not isinstance(item.get(k), str) or not item[k].strip() for k in ('title', 'start', 'end', 'source')):
                    raise ValueError('变更信息不完整')
                if len(item['title'].strip()) > 200 or '\n' in item['title'] or '\r' in item['title']:
                    raise ValueError('标题过长或包含换行')
                for key in ('start', 'end'):
                    value = item[key]
                    if not re.fullmatch(r'\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ', value):
                        raise ValueError('时间须使用 UTC 格式')
                    datetime.strptime(value, '%Y-%m-%dT%H:%M:%SZ')
                if item['end'] < item['start']:
                    raise ValueError('结束时间早于开始时间')
                uid = item.get('uid')
                if action == 'add':
                    if uid is not None:
                        raise ValueError('新增条目不能指定标识')
                    uid = secrets.token_hex(16) + '@pace.local'
                    before = None
                else:
                    if not isinstance(uid, str) or uid not in current or uid in touched or current[uid]['all_day']:
                        raise ValueError('原日程无效或重复修改')
                    before = copy.deepcopy(current[uid])
                    touched.add(uid)
                event = dict(uid=uid, title=item['title'].strip(), start=item['start'], end=item['end'], all_day=False)
                kind = item.get('type', before.get('type', 'event') if before else 'event')
                if kind not in ('task', 'event') or (before and kind != before.get('type', 'event')):
                    raise ValueError('日程类型无效或与原记录不一致')
                if kind == 'task':
                    if event['start'] != event['end']:
                        raise ValueError('任务截止时间须为同一时刻')
                    event['type'] = 'task'
                    event['completed'] = item.get('completed', before.get('completed', False) if before else False)
                    if type(event['completed']) is not bool:
                        raise ValueError('任务完成状态无效')
                elif 'completed' in item:
                    raise ValueError('只有任务可以设置完成状态')
                if 'reminder_minutes' in item or (before and 'reminder_minutes' in before):
                    reminder = item.get('reminder_minutes', before.get('reminder_minutes') if before else None)
                    if reminder is not None and (type(reminder) is not int or not 0 <= reminder <= 40320):
                        raise ValueError('提醒时间无效')
                    event['reminder_minutes'] = reminder
                if before and event == before:
                    action = 'same'
                projected[uid] = event
                rows.append(dict(id=len(rows), kind=action, source=item['source'], before=before, after=event))
            # Compare additions with the original calendar and every candidate move.
            # This stays conservative when users confirm only part of a preview.
            key = lambda e: (e['title'], e['start'], e['end'])
            occupied = {key(e) for e in current.values()}
            occupied.update(key(r['after']) for r in rows if r['kind'] == 'move')
            for row in rows:
                if row['kind'] != 'add':
                    continue
                signature = key(row['after'])
                if signature in occupied:
                    projected.pop(row['after']['uid'])
                    row['kind'] = 'same'
                else:
                    occupied.add(signature)
            ticket = secrets.token_hex(16)
            proposal = dict(ticket=ticket, revision=revision, rows=rows, editable=[r['id'] for r in rows if r['kind'] != 'same'], conflicts=conflicts(list(projected.values())))
            self.pending[ticket] = copy.deepcopy(proposal)
            if len(self.pending) > 100:
                self.pending.popitem(last=False)
            return proposal

    def commit_changes(self, ticket, revision, ids):
        with self.lock:
            if not isinstance(ticket, str) or not isinstance(ids, list) or not ids or any(type(i) is not int for i in ids) or len(ids) != len(set(ids)):
                raise ValueError('请选择有效的变更')
            if ticket in self.receipts:
                previous_ids, receipt = self.receipts[ticket]
                if previous_ids != ids or receipt['original_revision'] != revision:
                    raise Conflict('确认内容与原请求不同')
                return dict(copy.deepcopy(receipt), replayed=True)
            proposal = self.pending.get(ticket)
            if not proposal or proposal['revision'] != revision or not set(ids) <= set(proposal['editable']):
                raise Conflict('预览已失效，请重新核对')
            if self.calendar.get()['revision'] != revision:
                raise Conflict('日历已变化，请重新核对')
            del self.pending[ticket]
            results = []
            current_revision = revision
            for position, i in enumerate(ids):
                row = proposal['rows'][i]
                try:
                    state = self.calendar.change(current_revision, row['after'], row['kind'])
                    current_revision = state['revision']
                    results.append(dict(id=i, status='applied', uid=row['after']['uid']))
                except (OSError, ValueError):
                    results.append(dict(id=i, status='unknown', uid=row['after']['uid']))
                    results.extend(dict(id=remaining, status='not_attempted', uid=proposal['rows'][remaining]['after']['uid']) for remaining in ids[position + 1:])
                    break
            receipt = dict(original_revision=revision, revision=current_revision, results=results, replayed=False)
            self.receipts[ticket] = (ids[:], copy.deepcopy(receipt))
            if len(self.receipts) > 100:
                self.receipts.popitem(last=False)
            return receipt
