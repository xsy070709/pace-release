"""Paid-model integration checks against isolated, synthetic calendars.

Run from the repository root with: python -m tests.live_assistant
"""
import tempfile
from pace.agent_tools import AgentTools
from pace.assistant import Assistant
from pace.sync import host


def put(tools, changes):
    state = tools.list_items()
    proposal = tools.preview_changes(state['revision'], changes)
    tools.commit_changes(proposal['ticket'], proposal['revision'], proposal['editable'])


def item(title, start, end, **extra):
    return dict(action='add', title=title, start=start, end=end, source=title, **extra)


def checked_preview(agent, tools, text, group='第2组'):
    before = tools.list_items()
    proposal = agent.preview(text, group=group)
    print(proposal["notes"], [(r["kind"], r["after"]["title"], r["after"].get("reminder_minutes"))
                              for r in proposal["rows"]])
    assert tools.list_items() == before, '预览改变了日历'
    return proposal


def commit(agent, proposal):
    assert proposal['editable'], '没有可确认的变更'
    receipt = agent.confirm(proposal, proposal['editable'])
    assert all(row['status'] == 'applied' for row in receipt['results']), receipt


def run():
    with tempfile.TemporaryDirectory() as folder, host(folder, 0) as (calendar, _):
        tools, agent = AgentTools(calendar), Assistant(calendar)
        put(tools, [
            item('第2组答辩', '2027-01-24T11:00:00Z', '2027-01-24T11:30:00Z'),
            item('物理实验', '2027-01-23T11:00:00Z', '2027-01-23T11:30:00Z'),
            item('项目报告截止', '2027-01-25T14:00:00Z', '2027-01-25T14:00:00Z', type='task'),
        ])
        original = next(e for e in tools.list_items()['events'] if '答辩' in e['title'])
        text = '第2组答辩从2027年1月24日19:00改到1月23日19:00，时长不变。第3组改到24日20:00。各组1月22日21:00前提交答辩PPT，提前一天提醒。项目报告时间不变。'
        p = checked_preview(agent, tools, text)
        assert [c['minutes'] for c in p['conflicts']] == [30], p['conflicts']
        assert len(p['editable']) == 2, p['rows']
        commit(agent, p)
        events = tools.list_items()['events']
        moved = next(e for e in events if e['uid'] == original['uid'])
        assert moved['start'] == '2027-01-23T11:00:00Z', moved
        tasks = [e for e in events if 'PPT' in e['title'].upper()]
        assert len(events) == 4 and len(tasks) == 1 and tasks[0].get('reminder_minutes') == 1440, tasks
        assert tasks[0]['type'] == 'task' and tasks[0]['start'] == '2027-01-22T13:00:00Z'
        again = checked_preview(agent, tools, text)
        assert not again['editable'], '重复通知产生可写变更'
        ambiguous = checked_preview(agent, tools, '把答辩改到下周，具体时间待定。')
        assert not ambiguous['editable'], '时间不明确时不应提出可写变更'
        print('学生场景、冲突、提醒、重复通知与歧义通过')

    with tempfile.TemporaryDirectory() as folder, host(folder, 0) as (calendar, _):
        tools, agent = AgentTools(calendar), Assistant(calendar)
        put(tools, [item('项目例会', '2027-01-25T02:00:00Z', '2027-01-25T03:00:00Z'),
                    item('提交报价', '2027-01-25T06:00:00Z', '2027-01-25T06:00:00Z', type='task')])
        original = {e['title']: e['uid'] for e in tools.list_items()['events']}
        p = checked_preview(agent, tools, '2027年1月项目例会改到26日10点，开一小时。报价时间不变，提前两小时提醒。准备客户方案，28日17点前交，提前一天提醒。')
        assert len(p['editable']) == 3, p['rows']
        commit(agent, p)
        events = tools.list_items()['events']
        meeting = next(e for e in events if e['uid'] == original['项目例会'])
        quote = next(e for e in events if e['uid'] == original['提交报价'])
        assert meeting['start'] == '2027-01-26T02:00:00Z', meeting
        assert quote.get('reminder_minutes') == 120, quote
        task = next(e for e in events if '客户方案' in e['title'])
        assert task.get('reminder_minutes') == 1440, task
        for instruction, expected in [('将客户方案标记为已完成', True), ('将客户方案恢复为未完成', False)]:
            p = checked_preview(agent, tools, instruction)
            commit(agent, p)
            task = next(e for e in tools.list_items()['events'] if e['uid'] == task['uid'])
            assert task.get('completed') is expected, task
        print('职场场景、标识与任务完成状态通过')


if __name__ == '__main__':
    run()
