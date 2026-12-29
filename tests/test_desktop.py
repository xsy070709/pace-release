"""有 Tk 显示环境时，在隐藏的桌面窗口中检查勾选、失效与读回。"""

import unittest

from pace.store import Store


class DesktopTest(unittest.TestCase):
    def setUp(self):
        try:
            import tkinter as tk
            from pace.desk import Desktop
        except ImportError:
            self.skipTest("需要 Tk")
        try:
            root = tk.Tk()
        except tk.TclError:
            self.skipTest("需要可用的图形显示环境")
        root.withdraw()
        self.addCleanup(root.destroy)
        self.db = Store()
        self.addCleanup(self.db.close)
        self.ui = Desktop(root, self.db)
        root.update()
        self.addCleanup(lambda: root.after_cancel(self.ui.tick))

    def test_select_commit_and_change_calendar(self):
        ui = self.ui
        self.assertEqual(ui.selected(), [0, 2])
        self.assertIn("30 分钟", ui.warn["text"])
        ui.checks[0].set(False)
        ui.projected()
        self.assertIn("未发现", ui.warn["text"])
        self.assertEqual(len(self.db.get("A")["events"]), 3)
        ui.save()
        self.assertEqual(len(self.db.get("A")["events"]), 4)
        self.assertEqual(ui.selected(), [0])
        ui.switch("B")
        self.assertEqual(ui.selected(), [1, 3])
        ui.role.set("甲队")
        self.assertIsNone(ui.p)
        self.assertEqual(ui.button["state"], "disabled")

    def test_readback_invalidates_old_selection(self):
        ui = self.ui
        current = self.db.get("A")
        p = self.db.propose("A", current["notice"], current["role"], current["revision"])
        ack = self.db.apply("A", p["ticket"], p["editable"])
        ui.root.after_cancel(ui.tick)
        ui.poll()
        self.assertEqual(ui.state["revision"], ack["revision"])
        self.assertIsNone(ui.p)
        self.assertEqual(ui.selected(), [])
        ui.analyze()
        self.assertEqual(ui.selected(), [])
        self.assertIn("30 分钟", ui.warn["text"])
