"""Persistent conversation turns and user facts."""
import re
import json
import secrets
import sqlite3
import uuid
from contextlib import contextmanager
from pathlib import Path


def _text(value, maximum):
    if not isinstance(value, str) or not value.strip() or len(value) > maximum:
        raise ValueError("记忆内容为空或过长")
    return value.strip()


class MemoryStore:
    def __init__(self, path, *, account=False):
        self.path = str(path)
        self.account = account
        Path(self.path).parent.mkdir(parents=True, exist_ok=True)
        with self._connect() as db:
            db.executescript("""
                CREATE TABLE IF NOT EXISTS turns (
                    id INTEGER PRIMARY KEY AUTOINCREMENT, thread TEXT NOT NULL,
                    user TEXT NOT NULL, assistant TEXT NOT NULL);
                CREATE INDEX IF NOT EXISTS turns_thread ON turns(thread, id);
                CREATE TABLE IF NOT EXISTS private_context_turns (
                    turn_id INTEGER PRIMARY KEY REFERENCES turns(id) ON DELETE CASCADE);
                CREATE TABLE IF NOT EXISTS calendar_receipts (
                    turn_id INTEGER PRIMARY KEY REFERENCES turns(id) ON DELETE CASCADE,
                    token TEXT UNIQUE, editable INTEGER NOT NULL,
                    state TEXT NOT NULL, count INTEGER NOT NULL);
                CREATE TABLE IF NOT EXISTS workspace_receipts (
                    turn_id INTEGER PRIMARY KEY REFERENCES turns(id) ON DELETE CASCADE,
                    entity TEXT NOT NULL, action TEXT NOT NULL, ids TEXT NOT NULL);
                CREATE TABLE IF NOT EXISTS workspace_used (
                    turn_id INTEGER PRIMARY KEY REFERENCES workspace_receipts(turn_id) ON DELETE CASCADE);
                CREATE TABLE IF NOT EXISTS facts (
                    key TEXT PRIMARY KEY, value TEXT NOT NULL, updated INTEGER NOT NULL);
                CREATE TABLE IF NOT EXISTS display_links (
                    id TEXT PRIMARY KEY, remote INTEGER NOT NULL,
                    turn_id INTEGER UNIQUE REFERENCES turns(id) ON DELETE CASCADE,
                    fact_key TEXT UNIQUE REFERENCES facts(key) ON DELETE CASCADE,
                    CHECK ((turn_id IS NULL) != (fact_key IS NULL)));
                CREATE TABLE IF NOT EXISTS display_versions (
                    id TEXT PRIMARY KEY, metadata TEXT NOT NULL);
                CREATE TABLE IF NOT EXISTS display_workspace (
                    turn_id INTEGER PRIMARY KEY REFERENCES turns(id) ON DELETE CASCADE,
                    entity TEXT NOT NULL, action TEXT NOT NULL, count INTEGER NOT NULL);
                CREATE TABLE IF NOT EXISTS sequence (id INTEGER PRIMARY KEY AUTOINCREMENT);
                CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value TEXT NOT NULL);
                CREATE TABLE IF NOT EXISTS threads (name TEXT PRIMARY KEY);
                CREATE TABLE IF NOT EXISTS obsolete (
                    key TEXT NOT NULL, value TEXT NOT NULL, through_id INTEGER NOT NULL,
                    PRIMARY KEY(key,value));
            """)

    @contextmanager
    def _connect(self):
        db = sqlite3.connect(self.path, timeout=10)
        try:
            db.execute("PRAGMA foreign_keys=ON")
            with db:
                yield db
        finally:
            db.close()

    @staticmethod
    def _redact_old_value(db, key):
        values = db.execute("SELECT value FROM facts WHERE key=? UNION SELECT value FROM obsolete WHERE key=?",
                            (key,key)).fetchall()
        for old in values:
            db.execute("""UPDATE turns SET user=replace(user,?,'[已移除]'),
                          assistant=replace(assistant,?,'[已移除]')
                          WHERE instr(user,?)>0 OR instr(assistant,?)>0""", (old[0],)*4)
        db.execute("DELETE FROM obsolete WHERE key=?", (key,))

    def append(self, thread, user, assistant, *, calendar_edits=None, private_context=False):
        thread, user, assistant = _text(thread, 200), _text(user, 20000), _text(assistant, 20000)
        with self._connect() as db:
            turn = db.execute("INSERT INTO turns(thread,user,assistant) VALUES (?,?,?)",
                              (thread, user, assistant)).lastrowid
            if private_context:
                db.execute("INSERT INTO private_context_turns VALUES (?)", (turn,))
            if calendar_edits is not None:
                token = secrets.token_hex(16)
                db.execute("INSERT INTO calendar_receipts VALUES (?,?,?,'not_written',0)",
                           (turn, token, calendar_edits))
                if self.account:
                    db.execute("INSERT INTO display_links(id,remote,turn_id) VALUES (?,0,?)",
                               (str(uuid.uuid4()), turn))
                return token

    def calendar_receipt(self, body):
        """Flutter alone confirms a selection and verifies the calendar file.

        Commit 'saving' first so a crash between the two stores leaves an
        uncertain outcome. A previous turn or a query cannot start a write.
        """
        error = "日历回执与当前预览不符，请重新核对。"
        if (set(body) != {"thread", "turn", "state", "count"}
                or not isinstance(body["turn"], str) or not isinstance(body["thread"], str)
                or type(body["count"]) is not int
                or not 0 < body["count"] <= 2**31 - 1):
            raise ValueError(error)
        state, count = body["state"], body["count"]
        with self._connect() as db:
            db.execute("BEGIN IMMEDIATE")
            latest = self._version(db, body["thread"])
            row = db.execute("""SELECT turn_id, editable, state, count FROM calendar_receipts
                                JOIN turns ON turns.id=turn_id WHERE thread=? AND token=?""",
                             (body["thread"], body["turn"])).fetchone()
            if not row:
                raise ValueError(error)
            turn, editable, previous, selected = row
            if state == "saving":
                if turn != latest or previous not in ("not_written", "failed") or count > editable:
                    raise ValueError(error)
            elif state not in ("saved", "failed", "unknown") or previous != "saving" or selected != count:
                raise ValueError(error)
            db.execute("UPDATE calendar_receipts SET state=?, count=? WHERE turn_id=?",
                       (state, count, turn))
        return {"state": state, "count": count}

    @staticmethod
    def _version(db, thread):
        row = db.execute("SELECT value FROM settings WHERE key='active_thread'").fetchone()
        if thread != (row[0] if row else "默认"):
            raise ValueError("当前对话已切换，请重新核对。")
        return db.execute("""SELECT coalesce(max(t.id),0) FROM turns t
                             LEFT JOIN display_links l ON l.turn_id=t.id
                             WHERE t.thread=? AND coalesce(l.remote,0)=0""", (thread,)).fetchone()[0]

    def workspace_context(self, thread, *, consume_version=None):
        # A receipt can point to the subject of the immediately following turn
        # only. Consume before contacting the model: failure, cancellation or a
        # read do not insert a success turn, even after a process restart.
        with self._connect() as db:
            db.execute("BEGIN IMMEDIATE" if consume_version is not None else "BEGIN")
            version = self._version(db, thread)
            if consume_version is not None and consume_version != version:
                raise ValueError("会话已变化，请重新核对。")
            rows = db.execute("""SELECT entity,action,ids,turn_id FROM workspace_receipts
                                 JOIN turns ON turns.id=turn_id WHERE thread=?
                                 AND turn_id NOT IN (SELECT turn_id FROM workspace_used)
                                 ORDER BY turn_id DESC LIMIT 3""", (thread,)).fetchall()
            if not rows or rows[0][3] != version:
                return version, []
            if consume_version is not None:
                db.execute("INSERT INTO workspace_used(turn_id) VALUES (?)", (version,))
        return version, [dict(entity=e, action=a, ids=json.loads(ids)) for e, a, ids, _ in rows]

    def record_workspace(self, thread, version, entity, action, ids, label, result):
        # Commit the display turn and its typed, content-free reference together.
        with self._connect() as db:
            db.execute("BEGIN IMMEDIATE")
            if self._version(db, thread) != version:
                raise ValueError("对话已经变化，操作回执未保存。")
            turn = db.execute("INSERT INTO turns(thread,user,assistant) VALUES (?,?,?)",
                              (thread, label, result)).lastrowid
            db.execute("INSERT INTO workspace_receipts VALUES (?,?,?,?)",
                       (turn, entity, action, json.dumps(ids)))
            if self.account:
                db.execute("INSERT INTO display_links(id,remote,turn_id) VALUES (?,0,?)",
                           (str(uuid.uuid4()), turn))
                db.execute("INSERT INTO display_workspace VALUES (?,?,?,?)", (turn, entity, action, len(ids)))
            return turn

    @staticmethod
    def _display_page(db, thread, include_workspace, limit):
        # Reorder acknowledged pairs only within their own thread's slots.
        # Keep raw IDs intact for model context, redaction and local receipts.
        ids, groups = [], {}
        for turn, key, metadata in db.execute("""
                SELECT t.id,l.id,v.metadata FROM turns t
                LEFT JOIN display_links l ON l.turn_id=t.id
                LEFT JOIN display_versions v ON v.id=l.id
                LEFT JOIN workspace_receipts w ON w.turn_id=t.id
                LEFT JOIN display_workspace d ON d.turn_id=t.id
                LEFT JOIN private_context_turns p ON p.turn_id=t.id
                WHERE t.thread=? AND (? OR (w.turn_id IS NULL AND d.turn_id IS NULL AND p.turn_id IS NULL))
                ORDER BY t.id""", (thread, include_workspace)):
            meta = json.loads(metadata) if metadata else {}
            if "position" in meta:
                groups.setdefault(meta["thread_id"], []).append((meta["position"], key, len(ids), turn))
            ids.append(turn)
        for group in groups.values():
            for original, ordered in zip(group, sorted(group)):
                ids[original[2]] = ordered[3]
        # Select the page after sorting, but never load all conversation text.
        return {turn: i for i, turn in enumerate(ids[-limit:])}

    def history(self, thread, limit=10, *, include_workspace=True, display=False):
        thread = _text(thread, 200)
        limit = max(0, min(int(limit), 100))
        if not limit:
            return []
        with self._connect() as db:
            db.execute("BEGIN")
            page = None
            if display and self.account:
                page = self._display_page(db, thread, include_workspace, limit)
                if not page:
                    return []
                where = "t.id IN (" + ",".join("?" for _ in page) + ")"
                args = tuple(page)
            else:
                where = """thread=? AND (? OR (w.turn_id IS NULL AND d.turn_id IS NULL AND p.turn_id IS NULL))
                           AND (? OR coalesce(l.remote,0)=0) ORDER BY t.id DESC LIMIT ?"""
                args = (thread, include_workspace, display, limit)
            rows = db.execute("""SELECT t.id,user,assistant,c.state,c.editable,c.count,
                                        coalesce(w.turn_id,d.turn_id),l.remote FROM turns t
                                 LEFT JOIN calendar_receipts c ON c.turn_id=t.id
                                 LEFT JOIN workspace_receipts w ON w.turn_id=t.id
                                 LEFT JOIN display_workspace d ON d.turn_id=t.id
                                 LEFT JOIN private_context_turns p ON p.turn_id=t.id
                                 LEFT JOIN display_links l ON l.turn_id=t.id
                                 WHERE """ + where, args).fetchall()
            if page is not None:
                rows.sort(key=lambda row: page[row[0]], reverse=True)
            old = db.execute("SELECT value,through_id FROM obsolete ORDER BY length(value) DESC").fetchall()
        history = []
        for i,u,a,state,editable,count,workspace,remote in reversed(rows):
            for value,until in old:
                if i <= until:
                    u,a = u.replace(value, "[已更正]"), a.replace(value, "[已更正]")
            if display:
                # A previous proposal is context only. No token, executable
                # rows or private receipt data are passed to a model.
                message = dict(role="assistant", text=a.split("\n待确认的预览，未核实写入：", 1)[0])
                if remote:
                    message["synced"] = True
                if workspace is not None:
                    message["workspace"] = True
                elif state is not None:
                    message["calendar_write"] = dict(state=state, editable_count=editable, count=count)
                history.extend([dict(role="user", text=u), message])
            else:
                history.append(dict(user=u, assistant=a))
        return history

    def remember(self, key, value):
        key, value = _text(key, 200), _text(value, 4000)
        with self._connect() as db:
            old = db.execute("SELECT value FROM facts WHERE key=?", (key,)).fetchone()
            if old and old[0] != value:
                db.execute("""INSERT OR REPLACE INTO obsolete
                              SELECT ?,?,coalesce(max(id),0) FROM turns""", (key,old[0]))
            updated = db.execute("INSERT INTO sequence DEFAULT VALUES").lastrowid
            db.execute("INSERT INTO facts VALUES (?,?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value, updated=excluded.updated", (key, value, updated))
            if self.account:
                db.execute("INSERT OR IGNORE INTO display_links(id,remote,fact_key) VALUES (?,0,?)",
                           (str(uuid.uuid4()), key))

    def forget(self, key):
        with self._connect() as db:
            key = _text(key, 200)
            self._redact_old_value(db, key)
            return bool(db.execute("DELETE FROM facts WHERE key=?", (key,)).rowcount)

    def facts(self, query="", limit=100):
        if not isinstance(query, str) or len(query) > 20000:
            raise ValueError("查询无效")
        limit = max(0, min(int(limit), 100))
        with self._connect() as db:
            rows = db.execute("SELECT key,value FROM facts ORDER BY updated DESC").fetchall()
        if query:
            parts = re.findall(r"[\u4e00-\u9fff]+|[A-Za-z0-9]+", query.lower())
            terms = set()
            for part in parts:
                terms.add(part)
                if re.fullmatch(r"[\u4e00-\u9fff]+", part) and len(part) > 2:
                    terms.update(part[i:i+2] for i in range(len(part)-1))
            def score(row):
                text = (row[0] + " " + row[1]).lower()
                return sum(len(term) for term in terms if term in text)
            indexed = [(score(row), i, row) for i, row in enumerate(rows)]
            rows = [row for score_, i, row in sorted(indexed, key=lambda x: (-x[0], x[1]))
                    if score_ or any(k in row[0] for k in ("昵称", "姓名", "身份", "组别", "偏好"))]
        return dict(rows[:limit])

    def clear_thread(self, thread):
        with self._connect() as db:
            db.execute("DELETE FROM turns WHERE thread=?", (_text(thread, 200),))

    def active_thread(self):
        with self._connect() as db:
            row = db.execute("SELECT value FROM settings WHERE key='active_thread'").fetchone()
        return row[0] if row else "默认"

    def select_thread(self, name):
        with self._connect() as db:
            db.execute("INSERT OR IGNORE INTO threads VALUES (?)", (_text(name, 200),))
            db.execute("INSERT INTO settings VALUES ('active_thread',?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", (_text(name, 200),))

    def threads(self):
        with self._connect() as db:
            return [r[0] for r in db.execute(
                "SELECT '默认' UNION SELECT name FROM threads UNION SELECT thread FROM turns")]

    def search(self, term):
        with self._connect() as db:
            return db.execute("""SELECT thread,user,assistant FROM turns
                WHERE instr(user,?) OR instr(assistant,?) ORDER BY id DESC LIMIT 5""", (term, term)).fetchall()

    def clear(self):
        with self._connect() as db:
            db.execute("DELETE FROM turns")
            db.execute("DELETE FROM facts")
            db.execute("DELETE FROM settings")
            db.execute("DELETE FROM threads")
            db.execute("DELETE FROM obsolete")
