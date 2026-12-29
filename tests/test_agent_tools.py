import copy
import unittest

from pace.agent_tools import AgentTools
from pace.store import Conflict


class Calendar:
    def __init__(self):
        self.events = [dict(uid='one', title='课', start='2027-01-01T10:00:00Z', end='2027-01-01T11:00:00Z', all_day=False)]
        self.revision = 0
        self.fail = False

    def get(self):
        return dict(events=copy.deepcopy(self.events), revision=str(self.revision), notice='private sample')

    def change(self, revision, event, action):
        if self.fail:
            raise OSError('unknown write status')
        if revision != str(self.revision):
            raise Conflict('stale')
        self.events = [e for e in self.events if e['uid'] != event['uid']]
        self.events.append(copy.deepcopy(event))
        self.revision += 1
        return self.get()


class AgentToolsTest(unittest.TestCase):
    def setUp(self):
        self.calendar = Calendar()
        self.tools = AgentTools(self.calendar)
        self.add = dict(action='add', title='会议', start='2027-01-01T10:30:00Z', end='2027-01-01T11:30:00Z', source='开会')

    def test_preview_confirm_replay_and_conflict(self):
        self.assertNotIn('notice', self.tools.list_items())
        p = self.tools.preview_changes('0', [self.add])
        self.assertEqual(p['conflicts'][0]['minutes'], 30)
        self.assertEqual(len(self.calendar.events), 1)
        r = self.tools.commit_changes(p['ticket'], '0', [0])
        self.assertEqual(r['results'][0]['status'], 'applied')
        self.assertTrue(self.tools.commit_changes(p['ticket'], '0', [0])['replayed'])
        self.assertEqual(len(self.calendar.events), 2)

    def test_stale_and_validation(self):
        p = self.tools.preview_changes('0', [self.add])
        self.calendar.revision += 1
        with self.assertRaises(Conflict):
            self.tools.commit_changes(p['ticket'], '0', [0])
        with self.assertRaises(ValueError):
            self.tools.preview_changes('1', [dict(self.add, end='invalid')])
        with self.assertRaises(ValueError):
            self.tools.preview_changes('1', [dict(self.add, action='move', uid='missing')])

    def test_unknown_write_is_not_retried(self):
        p = self.tools.preview_changes('0', [self.add, dict(self.add, title='另一场')])
        self.calendar.fail = True
        r = self.tools.commit_changes(p['ticket'], '0', [0, 1])
        self.assertEqual(r['results'][0]['status'], 'unknown')
        self.assertEqual(r['results'][1]['status'], 'not_attempted')
        self.calendar.fail = False
        self.assertTrue(self.tools.commit_changes(p['ticket'], '0', [0, 1])['replayed'])
        self.assertEqual(len(self.calendar.events), 1)

    def test_duplicate_additions_and_original_survive_partial_move(self):
        same = dict(self.add, title='课', start='2027-01-01T10:00:00Z', end='2027-01-01T11:00:00Z')
        move = dict(same, action='move', uid='one', start='2027-01-01T12:00:00Z', end='2027-01-01T13:00:00Z')
        p = self.tools.preview_changes('0', [move, same, self.add, self.add])
        self.assertEqual(p['editable'], [0, 2])
        self.assertEqual([r['kind'] for r in p['rows']], ['move', 'same', 'add', 'same'])
        self.tools.commit_changes(p['ticket'], '0', [2])
        again = self.tools.preview_changes('1', [self.add])
        self.assertEqual(again['editable'], [])

    def test_title_validation_and_bounded_previews(self):
        for title in ['x\ny', 'x' * 201]:
            with self.assertRaises(ValueError):
                self.tools.preview_changes('0', [dict(self.add, title=title)])
        oldest = self.tools.preview_changes('0', [self.add])['ticket']
        for _ in range(100):
            self.tools.preview_changes('0', [self.add])
        self.assertEqual(len(self.tools.pending), 100)
        with self.assertRaises(Conflict):
            self.tools.commit_changes(oldest, '0', [0])

    def test_task_lifecycle_and_metadata_validation(self):
        task = dict(self.add, type='task', start='2027-01-02T12:00:00Z', end='2027-01-02T12:00:00Z')
        p = self.tools.preview_changes('0', [task])
        self.assertFalse(p['rows'][0]['after']['completed'])
        self.assertNotIn('reminder_minutes', p['rows'][0]['after'])
        self.tools.commit_changes(p['ticket'], '0', [0])
        uid = p['rows'][0]['after']['uid']
        move = dict(task, action='move', uid=uid, completed=True, reminder_minutes=60)
        p = self.tools.preview_changes('1', [move])
        self.tools.commit_changes(p['ticket'], '1', [0])
        inherited = dict(task, action='move', uid=uid)
        p = self.tools.preview_changes('2', [inherited])
        self.assertEqual(p['rows'][0]['kind'], 'same')
        self.assertEqual(p['editable'], [])
        p = self.tools.preview_changes('2', [dict(inherited, completed=False, reminder_minutes=None)])
        self.assertFalse(p['rows'][0]['after']['completed'])
        self.assertIsNone(p['rows'][0]['after']['reminder_minutes'])
        for invalid in [dict(task, end='2027-01-02T13:00:00Z'), dict(task, completed=1), dict(task, reminder_minutes=True), dict(task, reminder_minutes=40321), dict(inherited, type='event')]:
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                self.tools.preview_changes('2', [invalid])
        with self.assertRaises(ValueError):
            self.tools.preview_changes('2', [dict(self.add, completed=False)])

    def test_time_window_including_all_day_and_deadline(self):
        self.calendar.events.extend([
            dict(uid='deadline', title='截止', start='2027-01-01T11:00:00Z', end='2027-01-01T11:00:00Z', all_day=False),
            dict(uid='day', title='全天', start='2027-01-02', end='2027-01-03', all_day=True),
        ])
        self.assertEqual([e['uid'] for e in self.tools.list_items('2027-01-01T11:00:00Z', '2027-01-01T16:00:00Z')['events']], ['deadline'])
        self.assertEqual([e['uid'] for e in self.tools.list_items('2027-01-01T16:00:00Z', '2027-01-01T17:00:00Z')['events']], ['day'])
        with self.assertRaises(ValueError):
            self.tools.list_items(start='2027-01-01T11:00:00Z')
