import importlib
import sys
import types
import unittest
from unittest.mock import patch

from pace.extract import utc


class Store:
    def __init__(self):
        self.changes = []

    def change(self, revision, change, action):
        self.changes.append((revision, change, action))
        return {'events': [change], 'revision': '2', 'skipped': 0}


class TaskEditorTest(unittest.TestCase):
    def setUp(self):
        try:
            import tkinter as tk
            self.root = tk.Tk()
        except Exception:
            self.skipTest('需要 Tk 显示环境')
        self.root.withdraw()
        self.addCleanup(self.root.destroy)
        dav = types.ModuleType('pace.dav')
        dav.new_event = lambda title, start, end: dict(uid='new', title=title, start=utc(start), end=utc(end), all_day=False)
        with patch.dict(sys.modules, {'pace.dav': dav}):
            sys.modules.pop('pace.syncdesk', None)
            module = importlib.import_module('pace.syncdesk')
        self.addCleanup(lambda: sys.modules.pop('pace.syncdesk', None))
        self.ui = module.SyncDesktop.__new__(module.SyncDesktop)
        self.ui.root = self.root
        self.ui.offline = False
        self.ui.state = {'events': [], 'revision': '1', 'skipped': 0}
        self.ui.store = Store()
        self.ui.show_calendar = lambda state: None
        self.ui.invalidate = lambda text: None
        self.ui.connected = lambda: None

    def test_create_task_and_edit_completion_reminder(self):
        import tkinter as tk
        self.ui.editor()
        win = next(c for c in self.root.winfo_children() if isinstance(c, tk.Toplevel))
        box = win.winfo_children()[0]
        entries = [c for c in box.winfo_children() if isinstance(c, tk.Entry)]
        entries[0].insert(0, '提交材料')
        choices = next(c for c in box.winfo_children() if any(isinstance(w, tk.Radiobutton) for w in c.winfo_children()))
        next(w for w in choices.winfo_children() if isinstance(w, tk.Radiobutton) and w['value'] == 'task').invoke()
        next(w for w in box.winfo_children()[-1].winfo_children() if w['text'] == '保存').invoke()
        task = self.ui.store.changes[-1][1]
        self.assertEqual(task['type'], 'task')
        self.assertEqual(task['start'], task['end'])
        self.assertFalse(task['completed'])
        self.assertNotIn('reminder_minutes', task)
        self.ui.editor(dict(task, reminder_minutes=30))
        win = next(c for c in self.root.winfo_children() if isinstance(c, tk.Toplevel))
        box = win.winfo_children()[0]
        next(w for w in box.winfo_children() if isinstance(w, tk.Checkbutton)).invoke()
        alert = next(c for c in box.winfo_children() if any(isinstance(w, tk.OptionMenu) for w in c.winfo_children()))
        option = next(w for w in alert.winfo_children() if isinstance(w, tk.OptionMenu))
        option['menu'].invoke(1)
        next(w for w in box.winfo_children()[-1].winfo_children() if w['text'] == '保存').invoke()
        saved = self.ui.store.changes[-1][1]
        self.assertTrue(saved['completed'])
        self.assertIsNone(saved['reminder_minutes'])
        self.assertEqual(saved['uid'], task['uid'])
        self.ui.editor(saved)
        win = next(c for c in self.root.winfo_children() if isinstance(c, tk.Toplevel))
        box = win.winfo_children()[0]
        next(w for w in box.winfo_children() if isinstance(w, tk.Checkbutton)).invoke()
        alert = next(c for c in box.winfo_children() if any(isinstance(w, tk.OptionMenu) for w in c.winfo_children()))
        next(w for w in alert.winfo_children() if isinstance(w, tk.OptionMenu))['menu'].invoke(2)
        minutes = next(w for w in alert.winfo_children() if isinstance(w, tk.Entry))
        minutes.delete(0, 'end')
        minutes.insert(0, '120')
        next(w for w in box.winfo_children()[-1].winfo_children() if w['text'] == '保存').invoke()
        saved = self.ui.store.changes[-1][1]
        self.assertFalse(saved['completed'])
        self.assertEqual(saved['reminder_minutes'], 120)
