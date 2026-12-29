import tempfile
import unittest
from pathlib import Path
from concurrent.futures import ThreadPoolExecutor
from pace.memory_store import MemoryStore


class MemoryStoreTest(unittest.TestCase):
    def test_persistence_and_recall(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "memory.db"
            store = MemoryStore(path)
            store.remember("昵称", "小王")
            store.remember("饮食", "喜欢面食")
            store.remember("工作地点", "上海")
            store.append("old", "我在上海", "明白")
            store.remember("工作地点", "北京")
            self.assertEqual(store.history("old")[0]["user"], "我在[已更正]")
            self.assertEqual(store.search("上海")[0][1], "我在上海")
            store.append("old", "我在北京", "明白")
            store.append("one", "你好", "你好呀")
            store.select_thread("one")
            reopened = MemoryStore(path)
            self.assertEqual(reopened.active_thread(), "one")
            self.assertEqual(reopened.history("one"), [dict(user="你好", assistant="你好呀")])
            self.assertEqual(reopened.facts("工作地点在哪里"), {"工作地点": "北京", "昵称": "小王"})
            self.assertTrue(reopened.forget("工作地点"))
            self.assertEqual(reopened.search("北京"), [])
            self.assertEqual(len(reopened.history("old")), 2)
            self.assertFalse(reopened.forget("工作地点"))
            self.assertNotIn("工作地点", MemoryStore(path).facts())
            reopened.clear()
            self.assertEqual(reopened.history("one"), [])
            self.assertEqual(reopened.facts(), {})
            self.assertEqual(reopened.active_thread(), "默认")

    def test_threads_and_order(self):
        with tempfile.TemporaryDirectory() as tmp:
            store = MemoryStore(Path(tmp) / "m.db")
            with ThreadPoolExecutor(max_workers=4) as pool:
                list(pool.map(lambda i: store.append(str(i), "问" + str(i), "答"), range(8)))
            store.append("1", "第二句", "第二答")
            self.assertEqual(store.history("1", 1)[0]["user"], "第二句")
            self.assertEqual(len(store.history("1")), 2)
            store.clear_thread("1")
            self.assertEqual(store.history("1"), [])
            self.assertEqual(len(store.history("2")), 1)


if __name__ == "__main__":
    unittest.main()
