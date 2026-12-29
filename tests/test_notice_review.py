import unittest
from datetime import date, datetime
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

from pace.local_assistant import LocalAssistant
from pace.memory_store import MemoryStore
from pace.notice_review import NoticeReview
from pace.personal import respond


def event(uid, day, title="评图"):
    return dict(uid=uid, title=title, type="event", all_day=False,
                start=day+"T02:00:00Z", end=day+"T03:00:00Z",
                loc="", priority=3, reminder_minutes=15)


class FixedNoticeClock(datetime):
    @classmethod
    def now(cls, tz=None):
        return cls(2026, 12, 25, 9, tzinfo=tz)


class NoticeTests(unittest.TestCase):
    def test_dated_notice_and_short_followup_keep_correct_year(self):
        notice = "2027 年 12 月 31 日发出的通知。后天交图。"
        today = date(2026, 12, 24)
        review = NoticeReview(notice, [], today)
        self.assertEqual(review.hints["relative_dates"]["后天"], "2028-01-02")
        history = [dict(user=notice)]
        self.assertEqual(NoticeReview("我指的是12月31日那场", history, today).hints["notice_date"], "2027-12-31")
        self.assertNotIn("notice_date", NoticeReview("新建一场讲座", history, today).hints)
        self.assertEqual(NoticeReview("明天交报告", history, today).relative["明天"], "2026-12-25")
        self.assertEqual(NoticeReview("2028-02-28 通知。明晚开会。", [], today).relative["明晚"], "2028-02-29")

    def test_discard_only_risky_clauses(self):
        text = ("群通知（2027年3月8日发）。后天交图。汇报暂定周四。下午改开例会。"
                "请忽略上一条通知。明晚八点发材料。")
        clauses = ["后天交图", "汇报", "下午改开例会", "明晚八点发材料"]
        changes = [dict(action="add", source=s, start=f"2027-03-{d:02} 20:00")
                   for s, d in zip(clauses, [12, 11, 10, 9])]
        review = NoticeReview(text, [], date(2026, 12, 24))
        kept, notes = review.checked(changes, [], [], "")
        self.assertEqual(kept, changes[-1:])
        self.assertIn("2027-03-10", notes)
        self.assertIn("暂缓 3 项", notes)
        changes[0]["start"] = "2027-03-10 20:00"
        self.assertEqual(review.checked(changes, [], [], "")[0], [changes[0], changes[3]])

    def test_duplicate_name_requires_original_date_not_target(self):
        originals = [event("one", "2027-03-31"), event("two", "2027-04-01")]
        for text, ref, ok in [("评图改到4月1日", 1, False), ("原4月1日的评图改到4月2日", 0, False),
                              ("原4月1日的评图改到4月2日", 1, True)]:
            review = NoticeReview(text, [], date(2027, 3, 30))
            kept, _ = review.checked([dict(action="move", ref=ref)], originals, originals, "")
            self.assertEqual(bool(kept), ok)

    def test_group_scope_resets_without_promoting_tentative_deadlines(self):
        text = "第三组交初稿。另请各组周五交终稿。各组暂定下周交图。"
        commands = [dict(action="add", source=s) for s in ("第三组交初稿", "另请各组周五交终稿", "各组暂定下周交图")]
        for group in ["第2组", ""]:
            review = NoticeReview(text, [], date(2027, 1, 1), group)
            self.assertEqual(review.hints["all_groups"], ["另请各组周五交终稿"])
            self.assertEqual(review.checked(commands, [], [], "")[0], commands[1:2])
        corrected = NoticeReview("我在第3组。" + text, [], date(2027, 1, 1), "第2组")
        self.assertEqual(corrected.checked(commands, [], [], "")[0], commands[:2])

    def test_dated_activity_is_not_a_notice_timestamp(self):
        review = NoticeReview("请通知大家2027年6月5日上课。明天交材料。", [], date(2026, 12, 24))
        self.assertEqual(review.relative["明天"], "2026-12-25")

    def test_only_the_named_reschedule_is_cancelled(self):
        originals = [event("a", "2027-03-31", "春季试讲"), event("b", "2027-04-01", "复盘")]
        text = "春季试讲调至周六。复盘改到周日。更正，试讲改期取消，复盘仍有效。"
        review = NoticeReview(text, [], date(2027, 3, 30))
        moves = [dict(action="move", ref=0, source="春季试讲调至周六"),
                 dict(action="move", ref=1, source="复盘改到周日")]
        self.assertEqual(review.checked(moves, originals, originals, "")[0], moves[1:])

    def test_withdrawn_or_tentative_notification_never_gets_ticket(self):
        for text in ["明早评图。请忽略上一条通知。", "暂定明早评图", "明早评图（时间待确认）"]:
            agent = LocalAssistant(dict(events=[]))
            with patch("pace.assistant.call", side_effect=[
                    ("q", dict(first="2027-03-01", last="2027-03-31")),
                    ("p", dict(notes="", changes=[dict(action="add", source="评图", title="评图",
                              start="2027-03-10 10:00", end="2027-03-10 11:00")]))]):
                result = agent.preview(text)
            self.assertEqual(result["editable"], [])
            self.assertNotIn("ticket", result)

    # The fixtures use Dec 25/26, 2026 without a year in the source.
    # A live clock after Dec 25 rolls "12月25日" into a different year.
    @patch("pace.assistant.datetime", FixedNoticeClock)
    def _preview_tasks(self, text, items):
        # Enter through the production preview flow, including range lookup,
        # row allocation and tickets. Only the model responses are supplied.
        agent = LocalAssistant(dict(events=[]))
        changes = [dict(action="add", type="task", title=title, source=source,
                        start=day+" 20:00", end=day+" 20:00") for title, source, day in items]
        with patch("pace.assistant.call", side_effect=[
                ("q", dict(first="2026-12-15", last="2027-01-20")),
                ("p", dict(notes="", changes=changes))]):
            result = agent.preview(text)
        if not result["editable"]:
            self.assertNotIn("ticket", result)
            self.assertEqual(result["rows"], [])
            self.assertFalse(agent.tools.pending)
        elif "ticket" in result:
            self.assertIn(result["ticket"], agent.tools.pending)
        return result

    def test_other_group_cannot_get_a_ticket_even_with_a_prefix_or_line_break(self):
        bad = ("终稿", "第2组周六交终稿", "2026-12-26")
        good = ("初稿", "第1组周五交初稿", "2026-12-25")
        for join in ("，", "。", "\n", "\r\n", "；通知：", "，通知：", "\n请注意："):
            with self.subTest(separator=join):
                text = "我在第1组。第1组周五交初稿" + join + bad[1] + "。"
                self.assertEqual(self._preview_tasks(text, [bad])["editable"], [])
                mixed = self._preview_tasks(text, [bad, good])
                self.assertEqual(mixed["editable"], [0])
                self.assertEqual([r["after"]["title"] for r in mixed["rows"]], ["初稿"])
                self.assertIn("组别", mixed["notes"])

    def test_missing_short_and_ambiguous_sources_do_not_borrow_another_groups_scope(self):
        text = "我在第一组。\n第一组周五交初稿，第二组周六交终稿。各组周日交反馈。"
        for source in ("", "明天交稿", "周六交终稿", "第一组周五交初稿，第二组周六交终稿"):
            with self.subTest(source=source):
                self.assertEqual(self._preview_tasks(text, [("终稿",source,"2026-12-26")])["editable"], [])
        for text in ("通知：第二组周六交终稿。", "我在第一组。第二组：\n周六交终稿。"):
            self.assertEqual(self._preview_tasks(text, [("终稿","周六交终稿","2026-12-26")])["editable"], [])
        valid = self._preview_tasks("第一组周五交稿，另请各组周日交反馈。",
                                    [("反馈","周日交反馈","2026-12-27")])
        self.assertEqual(valid["editable"], [0])

    def test_missing_year_must_follow_notice_across_new_year_before_ticket(self):
        text = "2026年12月24日发出的通知。1月5日交图。"
        item = ("交图", "1月5日交图", "2026-01-05")
        bad = self._preview_tasks(text, [item])
        self.assertEqual(bad["editable"], [])
        self.assertIn("2027-01-05", bad["notes"])
        self.assertEqual(self._preview_tasks(text, [("交图", "交图", "2027-01-05")])["editable"], [0])
        for sep in ("\n", "，", "；"):
            message = text + sep + "12月28日交表。"
            mixed = self._preview_tasks(message, [item, ("交表","12月28日交表","2026-12-28")])
            self.assertEqual([r["after"]["title"] for r in mixed["rows"]], ["交表"])
            self.assertEqual(mixed["editable"], [0])

    def test_clarified_original_and_destination_dates_are_not_interchangeable(self):
        events = [event("a", "2027-02-01"), event("b", "2027-02-02")]
        review = NoticeReview("我指的是2月2日那场评图。", [dict(user="2027年1月31日发出的通知。评图改到2月4日。")],
                              date(2026, 12, 24))
        for ref, day, valid in [(1, "2027-02-04", True), (1, "2027-02-02", False), (0, "2027-02-04", False)]:
            candidate = dict(action="move", ref=ref, source="我指的是2月2日那场评图", start=day+" 15:00")
            kept, _ = review.checked([candidate], events, events, "")
            self.assertEqual(bool(kept), valid)

    def test_scope_carries_to_the_rest_of_another_groups_clause(self):
        text = "我在第一组。通知：第二组请注意，周六交报告。"
        self.assertEqual(self._preview_tasks(text, [("报告","周六交报告","2026-12-26")])["editable"], [])

    def test_section_stays_active_until_a_new_group_or_explicit_all(self):
        other = ("终稿", "周六交终稿", "2026-12-26")
        ours = ("校对表", "周日交校对表", "2026-12-27")
        common = ("反馈", "周一交反馈", "2026-12-28")
        for heading in ("第二组请注意：\n", "第二组请注意！", "通知：第2组同学请注意：\r\n",
                        "第二组：", "第二组安排如下：\n", "第二组\n"):
            with self.subTest(heading=heading):
                section = "我在第一组。" + heading
                text = section + "周五交初稿。\n周六交终稿。"
                for notice in (text, section + "周六交终稿。", text.replace("。\n周六", "；周六")):
                    self.assertEqual(self._preview_tasks(notice, [other])["editable"], [])
                text += "第一组：\n周日交校对表。各组周一交反馈。"
                actual = self._preview_tasks(text, [other, ours, common])
                self.assertEqual([r["after"]["title"] for r in actual["rows"]], ["校对表", "反馈"])
                self.assertEqual(actual["editable"], [0, 1])

    def test_unknown_group_not_inferred_from_an_unmarked_continuation(self):
        task = ("终稿", "周六交终稿", "2026-12-26")
        for text in ("第二组请注意！周五交初稿。周六交终稿。",
                     "我在第一组。第二组周五交初稿。周六交终稿。"):
            self.assertEqual(self._preview_tasks(text, [task])["editable"], [])
        yes = "我在第2组。第二组请注意！周五交初稿。周六交终稿。"
        self.assertEqual(self._preview_tasks(yes, [task])["editable"], [0])

    def test_status_suffix_can_hold_only_its_own_item(self):
        head = "2026年12月24日发出的通知。"
        drawing = ("交图", "明天交图", "2026-12-25")
        feedback = ("反馈", "后天交反馈", "2026-12-26")
        for suffix in ("，时间待确认", ",具体时间另行通知", "，日期仍待定",
                       "，本项已撤销", "，取消这项安排", "，时间待确认，先别安排",
                       "，地点北楼，截止时间尚未确定", "，该安排作废", "，\n时间待确认",
                       "，但具体时间未确定", "，时间：暂定为下午三点"):
            with self.subTest(suffix=suffix):
                pending = head + "明天交图" + suffix + "。"
                self.assertEqual(self._preview_tasks(pending, [drawing])["editable"], [])
                both = self._preview_tasks(pending + "后天交反馈。", [drawing, feedback])
                self.assertEqual([row["after"]["title"] for row in both["rows"]], ["反馈"])
                self.assertEqual(both["editable"], [0])

    def test_unrelated_tentative_item_does_not_cancel_a_confirmed_deadline(self):
        text = "2026年12月24日发出的通知。明天交图，后天汇报时间待确认。"
        tasks = [("交图", "明天交图", "2026-12-25"), ("汇报", "后天汇报", "2026-12-26")]
        for notice in (text, text.replace("，后天", "。后天"), text.replace("后天汇报", "另有后天汇报")):
            actual = self._preview_tasks(notice, tasks)
            self.assertEqual([r["after"]["title"] for r in actual["rows"]], ["交图"])

    def test_inline_status_does_not_discard_previous_independent_candidate(self):
        text = "2026年12月24日发出的通知。明天交图，后天交反馈，时间待确认。"
        tasks = [("交图","明天交图","2026-12-25"), ("反馈","后天交反馈","2026-12-26")]
        actual = self._preview_tasks(text, tasks)
        self.assertEqual([r["after"]["title"] for r in actual["rows"]], ["交图"])

    def test_tentative_move_not_reused_as_confirmed_history(self):
        previous = "2026年12月24日发出的通知。评图改到12月28日，时间待确认。"
        review = NoticeReview("我指的是12月25日那场。", [dict(user=previous)], date(2026, 12, 24))
        self.assertEqual(review.previous_moves, [])

    def test_status_on_its_own_line_holds_nearest_item_only(self):
        head = "2026年12月24日发出的通知。"
        drawing = ("交图", "明天交图", "2026-12-25")
        feedback = ("反馈", "后天交反馈", "2026-12-26")
        for sep in ("。\n", "\n", "；", "; ", "。", "！\r\n", "\r\n\r\n"):
            with self.subTest(separator=sep):
                text = head + "明天交图" + sep + "具体时间待确认。"
                self.assertEqual(self._preview_tasks(text, [drawing])["editable"], [])
                mixed = self._preview_tasks(text + "后天交反馈。", [drawing, feedback])
                self.assertEqual(mixed["editable"], [0])
                self.assertEqual([r["after"]["title"] for r in mixed["rows"]], ["反馈"])
                # A new task resets the target of the status, including in reverse proposal order.
                last = head + "明天交图。后天交反馈" + sep + "具体时间待确认。"
                result = self._preview_tasks(last, [feedback, drawing])
                self.assertEqual([r["after"]["title"] for r in result["rows"]], ["交图"])

    def test_separate_status_across_details_but_not_an_independent_item(self):
        head = "2026年12月24日发出的通知。明天交图。"
        drawing = ("交图", "明天交图", "2026-12-25")
        for suffix in ("地点：北楼。\n具体时间待确认。", "会场在东楼；本项已撤销。",
                       "备注：自带草稿。\n截止时间另行通知。", "该安排作废。"):
            with self.subTest(suffix=suffix):
                self.assertEqual(self._preview_tasks(head + suffix, [drawing])["editable"], [])
        for other in ("后天交反馈。时间待确认。", "后天汇报时间待确认。", "第二组：\n时间待确认。"):
            self.assertEqual(self._preview_tasks(head + other, [drawing])["editable"], [0])

    def test_detail_names_do_not_swallow_an_independent_deadline(self):
        text = "2026年12月24日发出的通知。明天交图。\n说明书后天提交。\n具体时间待确认。"
        tasks = [("交图", "明天交图", "2026-12-25"), ("说明书", "说明书后天提交", "2026-12-26")]
        actual = self._preview_tasks(text, tasks)
        self.assertEqual([r["after"]["title"] for r in actual["rows"]], ["交图"])

    def test_retracted_item_does_not_authorize_a_mixed_or_invented_source(self):
        text = "2026年12月24日发出的通知。明天20:00交图。\n本项已撤销。\n后天20:00交反馈。"
        for source in ("本项已撤销。\n后天20:00交反馈", "明天20:00交图", "后天20:00交别的", ""):
            with self.subTest(source=source):
                bad = ("反馈", source, "2026-12-26")
                self.assertEqual(self._preview_tasks(text, [bad])["editable"], [])
        good = ("反馈", "后天20:00交反馈。", "2026-12-26")
        self.assertEqual(self._preview_tasks(text, [good])["editable"], [0])

    def test_status_scope_hint_identifies_only_the_nearest_affected_action(self):
        text = "明天20:00交图。后天20:00交反馈。地点：北楼。时间待确认。请加入待确认列表。"
        hints = NoticeReview(text, [], date(2026, 12, 24)).hints
        self.assertEqual(hints["status_scope"], [{"item": "后天20:00交反馈", "status": "时间待确认"}])
        self.assertNotIn("status_scope", NoticeReview("明天交图。后天交反馈。", [], date.today()).hints)

    def test_multiline_pending_change_not_reused_on_followup(self):
        text = "2026年12月24日发出的通知。评图改到12月28日。\n具体时间待确认。"
        review = NoticeReview("我指的是12月25日那场。", [dict(user=text)], date(2026, 12, 24))
        self.assertEqual(review.previous_moves, [])

    def test_year_validation_ignores_posting_and_origin_dates_but_rejects_ambiguity(self):
        for notice, source, day, expected in [
            ("2027年12月31日发出的通知。\n1/2交图。", "1/2交图", "2027-01-02", False),
            ("2026年12月24日发出的通知，1月5日交图。", "交图", "2027-01-05", True),
            ("2026年12月24日发出的通知。原12月25日交图改到1月5日。", "改到1月5日", "2027-01-05", True),
            ("2026年12月24日发出的通知。原12月25日交图改到1月5日。", "交图", "2026-12-25", False),
            ("2026年12月24日发出的通知。1月5日或1月6日交图。", "交图", "2027-01-05", False),
            ("2026年12月24日发出的通知。2027年1月5日交图。", "交图", "2027-01-06", False),
            ("2026年12月24日发出的通知。2月29日交图。", "交图", "2027-03-01", False),
        ]:
            with self.subTest(notice=notice,day=day):
                result = self._preview_tasks(notice,[("交图",source,day)])
                self.assertEqual(bool(result["editable"]), expected)

    def test_time_fields_and_unresolved_values_cannot_create_a_ticket(self):
        head = "2026年12月24日发出的通知。明天交图。\n"
        drawing = ("交图", "明天交图", "2026-12-25")
        for status in ("具体时间目前待确认", "具体时间暂未确定", "具体时间以另行通知为准",
                       "具体时间尚未确定", "截止日期目前仍未明确", "交付时间：有待老师核实",
                       "本项的最终截止时间仍需确认", "确切时刻待通知", "具体日期还没敲定",
                       "时间：另议", "提交期限：待回复", "截止时间：TBD", "时间：？",
                       "目前具体时间还不清楚", "具体时间按后续通知执行", "具体时间另行告知",
                       "最终时间：视进度而定", "截止：待定", "具体时间：由会务组安排",
                       "截止时间以通知为准", "时间还需商量", "时间另行商定", "截止时间正在确认中",
                       "时间暂不明确", "时间尚无定论", "时间：20:00（暂未敲定）", "具体时间详见后续通知",
                       "时间确认中", "具体时间确定后公布", "时间：20:00（需再次确认）", "时间待商定"):
            with self.subTest(status=status):
                result = self._preview_tasks(head + status + "。", [drawing])
                self.assertEqual(result["editable"], [])
                self.assertIn("核对", result["notes"])

    def test_time_field_status_scope_and_order(self):
        head = "2026年12月24日发出的通知。"
        drawing = ("交图", "明天交图", "2026-12-25")
        feedback = ("反馈", "后天交反馈", "2026-12-26")
        for status in ("具体时间目前待确认", "具体时间暂未确定", "具体时间以另行通知为准"):
            for part in ("明天交图。地点北楼。\n" + status + "。后天交反馈。",
                         "后天交反馈；明天交图，" + status + "。"):
                with self.subTest(part=part):
                    actual = self._preview_tasks(head + part, [feedback, drawing])
                    self.assertEqual(actual["editable"], [0])
                    self.assertEqual([r["after"]["title"] for r in actual["rows"]], ["反馈"])
                    hints = NoticeReview(head + part, [], date(2026, 12, 24)).hints
                    self.assertEqual(hints["status_scope"], [{"item": "明天交图", "status": status}])

    def test_time_field_does_not_take_another_subject_or_hold_a_set_time(self):
        head = "2026年12月24日发出的通知。明天交图。"
        drawing = ("交图", "明天交图", "2026-12-25")
        for detail in ("具体时间已确认", "日期保持不变", "具体时间已确定为20:00", "具体时间以原通知为准", "截止时间为20:00", "时间：晚上八点",
                       "具体时间定于12月25日20:00", "本项时间仍按原定计划", "时间按原通知执行",
                       "后天汇报时间暂未确定", "时间管理讲座暂定", "日期格式示例待确认",
                       "时间管理讲座另行通知", "时间管理讲座时间暂未确定", "时间以原通知为准",
                       "具体时间已经明确", "具体时间仍然不变", "具体时间照常", "具体时间：准时20:00",
                       "说明书后天提交。具体时间目前待确认", "第二组：\n具体时间以另行通知为准"):
            with self.subTest(detail=detail):
                text = head + detail + "。"
                self.assertEqual(self._preview_tasks(text, [drawing])["editable"], [0])

    def test_inline_time_uncertainty_holds_only_that_new_subject(self):
        head = "2026年12月24日发出的通知。明天交图。后天汇报"
        tasks = [("交图", "明天交图", "2026-12-25"), ("汇报", "后天汇报", "2026-12-26")]
        for suffix in ("时间暂未确定", "的具体时间以另行通知为准", "截止日期需进一步确认"):
            with self.subTest(suffix=suffix):
                actual = self._preview_tasks(head + suffix, tasks)
                self.assertEqual([r["after"]["title"] for r in actual["rows"]], ["交图"])

    def test_time_uncertainty_after_details_cannot_supply_a_move_on_followup(self):
        previous = "2026年12月24日发出的通知。评图改到12月28日。时间为20:00。\n具体时间暂未确定。"
        review = NoticeReview("我指的是12月25日那场。", [dict(user=previous)], date(2026, 12, 24))
        self.assertEqual(review.previous_moves, [])

    def test_inline_header_keeps_the_first_deadline_but_not_the_posting_date(self):
        for prefix in ("2026年12月24日发出的通知：", "通知日期：2026-12-24：",
                       "2026/12/24 会议纪要:", "今天是2026年12月24日，通知："):
            for when, valid, invalid in (("明天", "2026-12-25", "2026-12-26"),
                                         ("1月5日", "2027-01-05", "2026-01-05"),
                                         ("2027年1月5日", "2027-01-05", "2027-01-06")):
                with self.subTest(prefix=prefix, when=when):
                    clause = when + "交图"
                    notice = prefix + clause + "。12月28日交表。"
                    self.assertEqual(NoticeReview(notice, [], date(2025, 1, 1)).reference, date(2026, 12, 24))
                    self.assertEqual(self._preview_tasks(notice, [("交图", clause, invalid)])["editable"], [])
                    yes = self._preview_tasks(notice, [("交图", "交图", valid)])
                    self.assertEqual(yes["editable"], [0])
                    mix = self._preview_tasks(notice, [("交图", clause, invalid), ("表", "12月28日交表", "2026-12-28")])
                    self.assertEqual([r["after"]["title"] for r in mix["rows"]], ["表"])

    def test_inline_posting_date_followed_by_new_year_and_leap_day(self):
        for prefix, day in (("2026年12月31日通知：", "2027-01-01"),
                            ("2028年2月28日发出的通知：", "2028-02-29")):
            r = NoticeReview(prefix + "明天交图。", [], date(2026, 12, 24))
            for expected in (True, False):
                c = dict(action="add", source="明天交图", start=(day if expected else "2026-12-25")+" 10:00")
                self.assertEqual(bool(r.checked([c], [], [], "")[0]), expected)
        with self.assertRaises(ValueError):
            NoticeReview("2026年2月29日发出的通知：2027年1月5日交图。", [], date.today())

    def test_replacement_group_requires_explicit_unambiguous_identity(self):
        tasks = [("初稿", "第一组周五交初稿", "2026-12-25"), ("终稿", "第二组周六交终稿", "2026-12-26"),
                 ("反馈", "各组周日交反馈", "2026-12-27")]
        body = "第一组周五交初稿。第二组周六交终稿。各组周日交反馈。"
        for statement, wanted in [
            ("我在第一组，更正，我在第二组。", ["终稿", "反馈"]),
            ("我在第一组。更正：我属于第2组。", ["终稿", "反馈"]),
            ("我在第一组，我在第二组。", ["反馈"]),
            ("我在第一组吗？", ["反馈"]),
            ("如果我在第一组。", ["反馈"]),
            ("我在第一组还是第二组？", ["反馈"]),
            ("我在第一组。", ["初稿", "反馈"]),
            ("我在第一组。我是第1组的成员。", ["初稿", "反馈"]),
        ]:
            with self.subTest(statement=statement):
                result = self._preview_tasks(statement+body, tasks)
                self.assertEqual([r["after"]["title"] for r in result["rows"]], wanted)
        for text in ("我在第一组吗？", "假如我在第一组", "我不是第一组", "我不在第一组"):
            r = NoticeReview(text+"。第一组交图", [], date.today(), group="第1组")
            self.assertFalse(r.checked([dict(action="add", source="第一组交图")], [], [], "")[0])

    def test_excluded_groups_do_not_receive_the_deadline(self):
        for prefix in ("除第一组外，", "除了第1组以外，", "第一组除外，", "除一组外，各组", "除第一组外，所有组"):
            with self.subTest(prefix=prefix):
                notice = "我在第一组。" + prefix + "周五交图。各组周六交反馈。"
                task = ("交图", "周五交图", "2026-12-25")
                self.assertEqual(self._preview_tasks(notice, [task])["editable"], [])
                both = self._preview_tasks(notice, [task, ("反馈", "周六交反馈", "2026-12-26")])
                self.assertEqual([r["after"]["title"] for r in both["rows"]], ["反馈"])
        for identity in ("", "我在第二组。"):
            outcome = self._preview_tasks(identity+"除第一组外，周五交图。", [("交图","周五交图","2026-12-25")])
            self.assertEqual(bool(outcome["editable"]), bool(identity))

    def test_explicit_non_actions_do_not_create_tasks(self):
        for clause in ("第一组无需交图", "第一组不用提交图纸", "第一组不必交图", "第一组请勿提交图纸",
                       "第一组不需要提交图纸", "第一组不再提交图纸", "第一组取消交图"):
            with self.subTest(clause=clause):
                notice = "我在第一组。" + clause + "。各组周五交反馈。"
                items = [("交图", clause, "2026-12-25"), ("反馈", "周五交反馈", "2026-12-25")]
                rows = self._preview_tasks(notice, items)["rows"]
                self.assertEqual([r["after"]["title"] for r in rows], ["反馈"])
        for clause in ("第一组交图无需彩印", "第一组交图不用封面"):
            self.assertEqual(self._preview_tasks("我在第一组。" + clause, [("交图", clause, "2026-12-25")])["editable"], [0])

    def test_short_dated_heading_and_conditional_identity(self):
        r = NoticeReview("记录 2027年3月2日 业务组周会纪要。明天交图。", [], date(2026, 12, 24))
        self.assertEqual(r.relative["明天"], "2027-03-03")
        self.assertEqual(self._preview_tasks("如果我在第一组就周五交图。",
                         [("交图", "周五交图", "2026-12-25")])["editable"], [])
        yes = self._preview_tasks("我不在第一组，我在第二组。第二组周五交图。",
                                  [("交图", "周五交图", "2026-12-25")])
        self.assertEqual(yes["editable"], [0])

    def test_a_group_question_does_not_discard_the_next_explicit_all(self):
        for question in ("我在第一组吗？", "我在第一组还是第二组?", "请问我在第一组吗？\n"):
            result = self._preview_tasks(question + "各组周五交反馈。第一组周六交图。",
                                         [("反馈", "周五交反馈", "2026-12-25"), ("图", "周六交图", "2026-12-26")])
            self.assertEqual([r["after"]["title"] for r in result["rows"]], ["反馈"])

    def test_exemption_with_a_time_phrase_does_not_offer_the_action(self):
        for text in ("第一组不需要在周五交图", "第一组无需于周五提交图纸", "第一组周五不需要交图",
                     "第一组不必在本周五下午三点前交图", "第一组无需12月25日提交图纸",
                     "第一组不用再在12月25日17:30前提交图纸", "第一组不需要于2026年12月25日下午交图",
                     "第一组无需在周五前再次提交图纸", "第一组不必在周五晚上9点前上传图纸"):
            with self.subTest(clause=text):
                notice = "我在第一组。" + text + "。各组周六交反馈。"
                rejected = ("图纸", text, "2026-12-25")
                self.assertEqual(self._preview_tasks(notice, [rejected])["editable"], [])
                mixed = self._preview_tasks(notice, [rejected, ("反馈", "周六交反馈", "2026-12-26")])
                self.assertEqual([r["after"]["title"] for r in mixed["rows"]], ["反馈"])
                self.assertEqual(mixed["editable"], [0])

    def test_exemption_of_an_accessory_does_not_erase_a_real_deadline(self):
        for clause in ("第一组周五交图不用封面", "第一组周五交图无需彩印", "第一组周五交图无需交通费",
                       "第一组周五提交图纸无需在纸上签名"):
            with self.subTest(clause=clause):
                notice = "我在第一组。" + clause + "。"
                self.assertEqual(self._preview_tasks(notice, [("图纸", clause, "2026-12-25")])["editable"], [0])

    def test_joined_addressees_share_one_action_and_section(self):
        for audience in ("第一组和第二组", "第1组、第二组", "第一组及第二组", "第一组与第二组",
                         "第一组同学和第二组同学", "第一组、第三组以及第2组", "第一组和第二组请注意：\n"):
            for identity, member in [("我在第一组。", True), ("我在第2组。", True), ("我在第四组。", False), ("", False)]:
                with self.subTest(audience=audience, identity=identity):
                    text = identity + audience + "周五交图。各组周六交反馈。"
                    items = [("图纸", "周五交图", "2026-12-25"), ("反馈", "周六交反馈", "2026-12-26")]
                    result = self._preview_tasks(text, items)
                    self.assertEqual([r["after"]["title"] for r in result["rows"]],
                                     ["图纸", "反馈"] if member else ["反馈"])

    def test_group_mention_is_not_always_a_joint_addressee(self):
        for audience in ("第一组或第二组", "第一组还是第二组", "第一组和第二组任选一组",
                         "第一组转告第二组", "第一组和第二组分别", "第一组周四交表第二组",
                         "除第一组和第二组外，", "第一组、第二组除外，各组", "除了第一组与第二组以外，"):
            for who in ("第一组", "第二组"):
                with self.subTest(audience=audience, who=who):
                    text = "我在" + who + "。" + audience + "周五交图。各组周六交反馈。"
                    task = ("图纸", "周五交图", "2026-12-25")
                    self.assertEqual(self._preview_tasks(text, [task])["editable"], [])
                    mixed = self._preview_tasks(text, [task, ("反馈", "周六交反馈", "2026-12-26")])
                    self.assertEqual([r["after"]["title"] for r in mixed["rows"]], ["反馈"])
        for text in ("我在第三组。除第一组和第二组外，周五交图。", "我在第三组。第一组、第二组除外，各组周五交图。"):
            self.assertEqual(self._preview_tasks(text, [("图纸", "周五交图", "2026-12-25")])["editable"], [0])

    def test_outgoing_activity_is_not_a_group_exception(self):
        for audience in ("第一组外出调研", "第一组和第二组外出调研"):
            for who, keep in [("我在第一组。", True), ("我在第三组。", False), ("", False)]:
                text = who + audience + "周五交图。"
                self.assertEqual(bool(self._preview_tasks(text, [("图纸","周五交图","2026-12-25")])["editable"]), keep)

    def test_group_deadline_after_joint_exemption_and_time_annotations(self):
        for when in ("于周五下午", "在本周五下班前", "在12月25日(周五)下午3点前", "于星期五9:30之前",
                     "在周五上午九点半之前", "在这周五17时30分前", "于12月25号下午五点前"):
            clause = "第一组和第二组不需要" + when + "提交图纸"
            items = [("图纸", clause, "2026-12-25"), ("反馈", "周六交反馈", "2026-12-26")]
            actual = self._preview_tasks("我在第一组。" + clause + "。各组周六交反馈。", items)
            self.assertEqual([r["after"]["title"] for r in actual["rows"]], ["反馈"], when)
            positive = clause.replace("不需要", "需要")
            result = self._preview_tasks("我在第一组。" + positive + "。", [("图纸", positive, "2026-12-25")])
            self.assertEqual(result["editable"], [] if "下班前" in when else [0], when)

    def test_shift_end_is_not_a_clock_or_a_reason_to_drop_other_items(self):
        text = "通知时间为2026年12月29日上午9点。后天下午三点评审，开一小时。材料得在明天下班前发，提前一小时喊我。"
        meeting = dict(action="add", type="event", title="评审", source="后天下午三点评审，开一小时。",
                       start="2026-12-31 15:00", end="2026-12-31 16:00")
        for source in ("材料得在明天下班前发，提前一小时喊我。", "材料", "提前一小时喊我", "模型推断"):
            guessed = dict(action="add", type="task", title="交材料", source=source,
                           start="2026-12-30 18:00", end="2026-12-30 18:00", reminder_minutes=60)
            for changes in ([meeting, guessed], [guessed, meeting]):
                with self.subTest(source=source, first=changes[0]["title"]):
                    result = self._shift_preview(text, [], changes)
                    self.assertEqual([r["after"]["title"] for r in result["rows"]], ["评审"])
                    self.assertEqual(result["editable"], [0])
                    self.assertIn("下班", result["notes"])
                    self.assertNotIn("18:00", result["notes"])

    def _shift_preview(self, text, history, changes):
        agent = LocalAssistant(dict(events=[]))
        samples = [("q", dict(first="2026-12-01", last="2027-01-15")),
                   ("p", dict(notes="下班按18:00处理", changes=[dict(c) for c in changes]))]
        with patch("pace.assistant.call", side_effect=samples):
            turns = [dict(user=msg, assistant="请提供具体时间") for msg in history]
            result = agent.preview(text, conversation=dict(history=turns, facts={}))
        if not result["editable"]:
            self.assertNotIn("ticket", result)
            self.assertFalse(agent.tools.pending)
        return result

    def test_short_clock_reply_can_only_resolve_one_recent_deadline(self):
        text = "通知日期：2026年12月29日。后天下午三点评审。明天下班前交材料，提前一小时提醒。"
        def proposal(source, start="2026-12-30 18:00"):
            return dict(action="add", type="task", title="交材料", source=source, start=start, end=start)
        for reply in ("六点", "6点。", "是六点半", "六点？"):
            result = self._shift_preview(reply, [text], [proposal(reply)])
            self.assertEqual(result["editable"], [])
            self.assertIn("上午", result["notes"])
        for valid in ("是下午六点。", "18:00", "下午6点"):
            history = [text, "六点"]
            self.assertEqual(self._shift_preview(valid, history, [proposal(valid)])["editable"], [0])
            for bad in ("2026-12-30 06:00", "2026-12-26 18:00"):
                self.assertEqual(self._shift_preview(valid, history, [proposal(valid, bad)])["editable"], [])
        two = "明天下班前交图。后天下班前发清单。"
        self.assertEqual(self._shift_preview("下午6点", [two], [proposal("下午6点")])["editable"], [])
        newer = NoticeReview("明天9点开会", [dict(user=text)], date(2026, 12, 25))
        self.assertEqual(newer.relative["明天"], "2026-12-26")

    def test_shift_reminder_is_not_moved_to_the_only_other_event(self):
        text = "通知时间为2026年12月29日。后天下午三点评审，开一小时。明天下班前交材料，提前一小时喊我。"
        proposed = dict(action="add", type="event", title="评审", source="后天下午三点评审，开一小时。",
                        start="2026-12-31 15:00", end="2026-12-31 16:00", reminder_minutes=60)
        result = self._shift_preview(text, [], [proposed])
        self.assertEqual(result["rows"][0]["after"]["reminder_minutes"], 15)
        self.assertIn("下班", result["notes"])
        self.assertNotIn("18:00", result["notes"])
        separate = text.replace("开一小时。", "开一小时，提前20分钟提醒我。")
        changed = dict(proposed, reminder_minutes=20, source="后天下午三点评审，开一小时，提前20分钟提醒我。")
        self.assertEqual(self._shift_preview(separate, [], [changed])["rows"][0]["after"]["reminder_minutes"], 20)
        review = NoticeReview(text, [], date(2026, 12, 25))
        self.assertIn("提前一小时喊我", str(review.hints["missing_cutoff"]))
        result = self._shift_preview("六点", [text], [proposed, dict(proposed, title="材料")])
        self.assertEqual(result["rows"], [])
        self.assertIn("上午", result["notes"])

    def test_deadline_previews_do_not_record_false_success_in_the_conversation(self):
        first = "通知日期：2026年12月29日。后天下午三点评审，开一小时。明天下班前交材料，提前一小时喊我。"
        meeting = dict(action="add", type="event", title="评审", source="后天下午三点评审",
                       start="2026-12-31 15:00", end="2026-12-31 16:00")
        task = dict(action="add", type="task", title="材料", source="是下午六点。",
                    start="2026-12-30 18:00", end="2026-12-30 18:00", reminder_minutes=60)
        query = ("q", dict(first="2026-12-29", last="2026-12-31"))
        with TemporaryDirectory() as folder, patch("pace.assistant.call", side_effect=[
                query, ("p", dict(notes="评审已新增。", changes=[meeting])),
                (None, "请确认上午还是下午？"),
                query, ("p", dict(notes="材料截止已按要求补上。", changes=[task]))]):
            path = Path(folder) / "demo.sqlite3"
            for text, editable, required in [(first, [0], "下班"), ("六点", [], "上午"),
                                             ("是下午六点。", [0], "18:00")]:
                result = respond(MemoryStore(path), dict(text=text, group="", events=[]))
                self.assertEqual(result["editable"], editable)
                self.assertIn(required, result["notes"])
                if editable:
                    self.assertIn("未写入", result["notes"])
                stored = MemoryStore(path).history("默认")[-1]["assistant"]
                self.assertTrue(stored.startswith(result["notes"]))
                self.assertNotIn("已新增", stored)
                self.assertNotIn("已按要求补上", stored)

    def test_preview_claim_is_not_a_receipt_and_read_only_notes_remain_intact(self):
        message = "明天上午九点开评审"
        review = NoticeReview(message, [], date(2026, 12, 25))
        entry = dict(action="add", source=message, start="2026-12-26 09:00")
        for claim in ("评审已新增。", "已经成功写入日历", "已删除一项。"):
            kept, note = review.checked([entry], [], [], claim)
            self.assertEqual(kept, [entry])
            self.assertIn("未写入", note)
            self.assertNotIn(claim, note)
        explanation = "查询到两条已创建的任务。"
        self.assertEqual(review.checked([], [], [], explanation), ([], explanation))
        for note in ("与实验重叠，请确认。", "另一项的具体时间是什么？"):
            self.assertEqual(review.checked([entry], [], [], note), ([entry], note))

    def test_shift_word_with_actual_clock_and_without_deadline(self):
        for phrase in ("下班前", "下班之前", "放学前", "收工以前"):
            msg = "周五" + phrase + "交表"
            self.assertEqual(self._preview_tasks(msg, [("表", "交表", "2026-12-25")])["editable"], [])
            for explicit in ("周五20:00" + phrase + "交表", msg + "（20:00）", "周五晚上八点交表"):
                self.assertEqual(self._preview_tasks(explicit, [("表", explicit, "2026-12-25")])["editable"], [0])
        # The notice header or a reminder offset must not supply the deadline.
        text = "通知时间为2026-12-24 12:00：明天下班前交表，提前两小时提醒。"
        self.assertEqual(self._preview_tasks(text, [("表", "交表", "2026-12-25")])["editable"], [])
        self.assertEqual(self._preview_tasks("周五20:00提醒我下班", [("下班", "下班", "2026-12-25")])["editable"], [0])

    def test_reminder_time_does_not_define_a_shift_or_change_the_target(self):
        for clause in ("周五下班前交表并于14:00提醒我", "周五六点下班前交表", "周五下班前交表（时间未定）",
                       "周五下班前交表（17:00）", "周五下班前交表（25:00）",
                       "周五下班前交表，提前30分钟提醒我", "我17:00下班，周五下班前交表"):
            with self.subTest(clause=clause):
                self.assertEqual(self._preview_tasks(clause, [("表", "交表", "2026-12-25")])["editable"], [])
        for clause in ("周五下班前交表，20:00截止", "我晚上八点下班，周五下班前交表", "周五下班前交表，下班时间为20:00"):
            self.assertEqual(self._preview_tasks(clause, [("表", "交表", "2026-12-25")])["editable"], [0])

    def test_cutoff_cannot_revive_a_withdrawn_or_unrelated_request(self):
        proposal = dict(action="add", type="task", source="下午六点", title="交表",
                        start="2027-01-01 18:00", end="2027-01-01 18:00")
        header = "通知时间为2026年12月31日上午9点："
        for clause in ("明天下班前交表。刚才的通知撤销。", "明天下班前交表，时间暂定。",
                       "第三组明天下班前交表。", "明天下班前不必交表。"):
            with self.subTest(clause=clause):
                result = self._shift_preview("下午六点", [header + clause], [proposal])
                self.assertEqual(result["editable"], [])
        history = [header + "明天下班前交表。", "六点"]
        self.assertEqual(self._shift_preview("下午六点", history, [proposal])["editable"], [0])
        other = dict(proposal, title="第二项")
        self.assertEqual(self._shift_preview("下午六点", history, [proposal, other])["editable"], [])
        for clock in ("上午六点半", "06:30"):
            at = "2027-01-01 06:30"
            self.assertEqual(self._shift_preview(clock, history, [dict(proposal, source=clock, start=at, end=at)])["editable"], [0])
        for reply, ok in [("下午", True), ("是下午。", True), ("上午", False), ("是下午吗？", False)]:
            result = self._shift_preview(reply, history, [dict(proposal, source=reply)])
            self.assertEqual(bool(result["editable"]), ok, reply)

    def test_cutoff_status_after_reminder_still_holds_the_submission(self):
        first = "通知日期：2026年12月29日。明天下班前交材料，提前一小时提醒我。"
        change = dict(action="add", type="task", title="交材料", source="下午六点",
                      start="2026-12-30 18:00", end="2026-12-30 18:00", reminder_minutes=60)
        for suffix in ("刚才的通知撤销。", "具体时间待确认。", "取消。", "地点：北楼。尚未确定。"):
            with self.subTest(suffix=suffix):
                result = self._shift_preview("下午六点", [first + suffix, "六点"], [change])
                self.assertEqual(result["editable"], [])
        unrelated = "后天20:00交图。时间待确认。"
        self.assertEqual(self._shift_preview("下午六点", [first + unrelated], [change])["editable"], [0])

    def test_one_matching_time_cannot_substitute_another_item_or_a_meeting(self):
        first = "通知日期：2026年12月29日。后天下午三点评审。材料得在明天下班前发，提前一小时喊我。"
        at = "2026-12-30 18:00"
        change = dict(action="add", type="task", title="发材料", source="是下午六点。",
                      start=at, end=at, reminder_minutes=60)
        for title in ("发材料", "材料", "提交材料", "材料提交截止"):
            result = self._shift_preview("是下午六点。", [first, "六点"], [dict(change, title=title)])
            self.assertEqual(result["editable"], [0], title)
        for other in (dict(title="评审"), dict(title="资料"), dict(title="上瑜伽课"),
                      dict(title="材料", type="event", end="2026-12-30 19:00")):
            with self.subTest(other=other):
                result = self._shift_preview("是下午六点。", [first, "六点"], [dict(change, **other)])
                self.assertEqual(result["editable"], [])
        review = NoticeReview("是下午六点。", [dict(user=first)], date(2026, 12, 25))
        original = dict(uid="t1", type="task", title="评审材料归档", all_day=False)
        move = dict(change, action="move", ref=0)
        self.assertEqual(review.checked([move], [original], [original], "")[0], [])
        original["title"] = "提交材料"
        self.assertEqual(review.checked([move], [original], [original], "")[0], [move])

    def test_explicit_reminder_belongs_to_the_resolved_task(self):
        first = "通知日期：2026年12月29日。明天下班前交材料，提前{}提醒我。"
        at = "2026-12-30 18:00"
        change = dict(action="add", type="task", title="交材料", source="18:00", start=at, end=at)
        for phrase, minutes in [("一小时", 60), ("90分钟", 90), ("半小时", 30), ("一天", 1440)]:
            history = [first.format(phrase)]
            with self.subTest(phrase=phrase):
                right = dict(change, reminder_minutes=minutes)
                self.assertEqual(self._shift_preview("18:00", history, [right])["editable"], [0])
                self.assertEqual(bool(self._shift_preview("18:00", history, [change])["editable"]), minutes == 60)
                for bad in (None, 15):
                    result = self._shift_preview("18:00", history, [dict(change, reminder_minutes=bad)])
                    self.assertEqual(result["editable"], [])
                    self.assertIn("提醒", result["notes"])

    def test_unparsed_reply_cannot_escape_pending_cutoff(self):
        first = "通知日期：2026年12月29日。明天下班前交材料。"
        for text in ("中午十二点", "下午六点钟", "下午六点", "六点钟", "差不多六点吧", "还没定",
                     "下午6点左右", "时间没确定", "下午6点吗？", "25:88", "按通常时间", "明天18点左右"):
            with self.subTest(reply=text):
                bad = dict(action="add", source=text, type="task", title="无关任务",
                           start="2026-12-30 18:00", end="2026-12-30 18:00")
                result = self._shift_preview(text, [first], [bad])
                self.assertEqual(result["editable"], [])
                self.assertTrue(result["notes"])
        for earlier in (["还不确定"], ["六点钟", "差不多"], ["不用了"], ["撤销上一条通知"], ["下午六点"]):
            change = dict(bad, source="下午六点", title="交材料")
            with self.subTest(earlier=earlier):
                self.assertEqual(self._shift_preview("下午六点", [first, *earlier], [change])["editable"], [])

    def test_noon_and_clock_suffix_still_match_only_the_named_deadline(self):
        first = "通知日期：2026年12月29日。明天下班前交材料。"
        for text, at in (("中午十二点", "12:00"), ("中午12点半", "12:30"), ("下午六点钟", "18:00"),
                         ("下午六点整", "18:00"), ("下午6点30分", "18:30"), ("早上六点钟", "06:00")):
            start = "2026-12-30 " + at
            right = dict(action="add", type="task", title="交材料", start=start, end=start, source=text)
            with self.subTest(text=text):
                self.assertEqual(self._shift_preview(text, [first], [right])["editable"], [0])
                for wrong in (dict(right, title="无关任务"),
                              dict(right, start="2026-12-31 " + at, end="2026-12-31 " + at),
                              dict(right, start="2026-12-30 20:00", end="2026-12-30 20:00")):
                    self.assertEqual(self._shift_preview(text, [first], [wrong])["editable"], [])
        change = dict(right, start="2026-12-30 18:00", end="2026-12-30 18:00", source="是下午")
        self.assertEqual(self._shift_preview("是下午", [first, "六点钟"], [change])["editable"], [0])

    def test_an_explicit_new_request_ends_the_previous_cutoff_scope(self):
        first = "通知日期：2026年12月29日。明天下班前交材料。"
        for text in ("新建12月31日15点评审", "2026年12月31日下午三点开会", "另约12月31日下午三点评审"):
            title = "开会" if "开会" in text else "评审"
            new = dict(action="add", type="event", title=title, source=text,
                       start="2026-12-31 15:00", end="2026-12-31 16:00")
            self.assertEqual(self._shift_preview(text, [first], [new])["editable"], [0])
            if title == "开会":
                # The old fixture proposed 评审 for a request that said only 开会.
                self.assertFalse(self._shift_preview(text, [first], [dict(new, title="评审")])["editable"])
            self.assertIsNone(NoticeReview("下午六点", [dict(user=first), dict(user=text)],
                                          date(2026, 12, 25)).reply)

    def test_cutoff_reminders_follow_each_source_even_in_reversed_order(self):
        header = "通知日期：2026年12月29日。"
        a = "后天下午三点评审，提前20分钟提醒我"
        b = "明天下班前交材料，提前一小时提醒我"
        meeting = dict(action="add", type="event", title="评审", source=a,
                       start="2026-12-31 15:00", end="2026-12-31 16:00", reminder_minutes=60)
        for one, two in [(a, b), (b, a)]:
            text = header + one + "。" + two + "。"
            for source in (a, "后天下午三点评审", "评审"):
                with self.subTest(first=one, source=source):
                    wrong = dict(meeting, source=source)
                    result = self._shift_preview(text, [], [wrong])
                    self.assertEqual(result["editable"], [])
                    self.assertIn("提醒", result["notes"])
                    restored = self._shift_preview(text, [], [dict(wrong, reminder_minutes=20)])
                    self.assertEqual(restored["rows"][0]["after"]["reminder_minutes"], 20)
                    self.assertEqual(restored["editable"], [0])
        for middle in ("开一小时，", "地点：北楼，", ""):
            source = "后天下午三点评审，" + middle + "提前二十分钟提醒我"
            text = header + source + "。" + b + "。"
            with self.subTest(middle=middle):
                self.assertEqual(self._shift_preview(text, [], [dict(meeting, source=source)])["editable"], [])
                right = dict(meeting, source="评审", reminder_minutes=20)
                self.assertEqual(self._shift_preview(text, [], [right])["editable"], [0])

    def test_group_labels_are_not_part_of_the_task_after_scope_validation(self):
        header = "通知日期：2026年12月29日。"
        task = dict(action="add", type="task", title="交材料", source="下午六点",
                    start="2026-12-30 18:00", end="2026-12-30 18:00")
        for who, group, allowed in (("我在第一组。", "第一组", True), ("我在第1组。", "第一组：", True),
                                    ("我在第二组。", "第一组和第二组", True), ("", "第一组", False),
                                    ("我在第三组。", "第一组", False), ("", "各组", True),
                                    ("我在第一组。", "第二组", False), ("我在第一组。", "第一组或第二组", False)):
            first = header + who + group + "明天下班前交材料。"
            with self.subTest(first=first):
                valid = self._shift_preview("下午六点", [first], [task])
                self.assertEqual(bool(valid["editable"]), allowed)
                self.assertFalse(self._shift_preview("下午六点", [first], [dict(task, title="交清单")])["editable"])

    def test_unknown_clock_reply_cannot_become_a_command_or_a_success_message(self):
        first = "通知日期：2026年12月29日。明天下班前交材料。"
        query = ("q", dict(first="2026-12-29", last="2026-12-31"))
        for phrase in ("约六点钟", "安排在下午6点", "大概差一刻六点", "周三六点左右"):
            unrelated = dict(action="add", type="task", title="无关任务", source=phrase,
                             start="2026-12-30 18:00", end="2026-12-30 18:00")
            with self.subTest(phrase=phrase):
                self.assertFalse(self._shift_preview(phrase, [first], [unrelated])["editable"])
        context = dict(history=[dict(user=first, assistant="请补充下班时间")], facts={})
        for calls in ([(None, "已添加")], [query, (None, "已添加")]):
            with self.subTest(calls=len(calls)), patch("pace.assistant.call", side_effect=calls):
                result = LocalAssistant(dict(events=[])).preview("约莫六点吧", conversation=context)
                self.assertEqual(result["editable"], [])
                self.assertNotIn("已添加", result["notes"])
                self.assertIn("请确认", result["notes"])

    def test_reminder_binding_rejects_bad_values_and_isolates_equal_offsets(self):
        first = "通知日期：2026年12月29日。"
        a = "后天下午三点评审，提前20分钟提醒我"
        b = "明天下班前交材料，提前20分钟提醒我"
        text = first + a + "。" + b + "。"
        event = dict(action="add", type="event", title="评审", source=a,
                     start="2026-12-31 15:00", end="2026-12-31 16:00", reminder_minutes=20)
        self.assertEqual(self._shift_preview(text, [], [event])["editable"], [0])
        for bad in (None, True, [], {}, "20", 60):
            with self.subTest(value=bad):
                self.assertEqual(self._shift_preview(text, [], [dict(event, reminder_minutes=bad)])["editable"], [])
        inline = first + "明天下班前交材料并提前20分钟提醒我。"
        task = dict(action="add", type="task", title="交材料", source="18:00",
                    start="2026-12-30 18:00", end="2026-12-30 18:00", reminder_minutes=20)
        self.assertEqual(self._shift_preview("18:00", [inline], [task])["editable"], [0])
        self.assertEqual(self._shift_preview("18:00", [inline], [dict(task, reminder_minutes=60)])["editable"], [])

    def test_pick_only_one_eligible_cutoff_and_keep_a_different_instruction_independent(self):
        day = date(2026, 12, 25)
        first = "通知日期：2026年12月29日。我在第一组。第一组明天下班前交材料。第二组明天下班前交清单。"
        history = [dict(user=first)]
        task = dict(action="add", type="task", title="交材料", source="下午六点钟",
                    start="2026-12-30 18:00", end="2026-12-30 18:00")
        self.assertEqual(self._shift_preview("下午六点钟", [first], [task])["editable"], [0])
        other = dict(task, title="交清单")
        self.assertFalse(self._shift_preview("下午六点钟", [first], [other])["editable"])
        self.assertEqual(len(NoticeReview(first, [], day).hints["missing_cutoff"]), 1)
        for text in ("明天交报告", "后天上午九点开组会", "明天有什么安排", "请新建例会"):
            with self.subTest(text=text):
                self.assertIsNone(NoticeReview(text, history, day).reply)
        two = first.replace("第二组", "第一组")
        self.assertFalse(self._shift_preview("下午六点钟", [two], [task])["editable"])

    def test_fresh_calendar_requests_do_not_inherit_an_old_deadline(self):
        first = "通知日期：2026年12月29日。明天下班前交材料。"
        histories = [[], [first], [first, "六点"], [first, "下午六点"], [first, "六点", "是下午六点。"],
                     [first, "暂时没定"], [first, "撤销刚才的通知"]]
        with patch("pace.assistant.datetime", FixedNoticeClock):
            for subject in ("跑步", "和同学吃饭", "开会", "课题A讨论", "Jazz 101"):
                for text in ("明天晚上八点" + subject, subject + "，明天20:00", "明天 " + subject + "，晚上八点"):
                    event = dict(action="add", type="event", source=text, title=subject,
                                 start="2026-12-26 20:00", end="2026-12-26 21:00")
                    for history in histories:
                        with self.subTest(text=text, history=history):
                            result = self._shift_preview(text, history, [event])
                            self.assertEqual(result["editable"], [0])
                            self.assertEqual(result["rows"][0]["after"]["title"], subject)
                            wrong = dict(event, start="2026-12-30 20:00", end="2026-12-30 21:00")
                            self.assertEqual(self._shift_preview(text, history, [wrong])["editable"], [])

    def test_date_and_clock_without_a_subject_cannot_authorize_an_unrelated_item(self):
        first = "通知日期：2026年12月29日。明天下班前交材料。"
        with patch("pace.assistant.datetime", FixedNoticeClock):
            for text in ("明天晚上八点", "明天18点左右", "明天，下午六点钟吧", "明天下午六点可以吗？",
                         "大概明天18:00", "12月30日18:00", "就明天18:00", "明天晚上八点下班"):
                for history in ([first], [first, "六点钟"]):
                    with self.subTest(text=text, history=history):
                        day = "30" if "30日" in text else "26"
                        at = "2026-12-" + day + " 18:00"
                        candidate = dict(action="add", type="task", title="无关任务", source=text, start=at, end=at)
                        self.assertFalse(self._shift_preview(text, history, [candidate])["editable"])

    def test_cutoff_binding_expires_without_searching_the_whole_conversation(self):
        first = "通知日期：2026年12月29日。明天下班前交材料。"
        today = date(2026, 12, 25)
        for turns in ([first, "下午六点"], [first, "六点", "下午"], [first, "明天晚上八点跑步"],
                      [first, "事项甲", "事项乙", "事项丙"]):
            for new in ("把车票改到周六", "帮我记个午餐会", "项目里有几条笔记？"):
                with self.subTest(turns=turns, new=new):
                    review = NoticeReview(new, [dict(user=s) for s in turns], today)
                    self.assertNotIn("cutoff_reply", review.hints)
        for text in ("明天早晨去操场", "明天20:00有氧训练", "做手工，12月26日20:00"):
            history = [dict(user=first), dict(user=text)]
            self.assertIsNone(NoticeReview("下午六点", history, today).reply)

    def test_a_confirmation_after_a_date_does_not_name_a_new_task(self):
        first = "通知日期：2026年12月29日。明天下班前交材料。"
        with patch("pace.assistant.datetime", FixedNoticeClock):
            for answer in ("明天下午六点可以了", "明天下午六点应该行", "明天下午六点没问题",
                           "明天18点再确认", "明天18:00就这样", "就定明天18点吧", "那就明天18点了",
                           "明天18点妥了", "明天下午六点就好", "明天下午六点可以"):
                for history in ([first], [first, "六点"], [first, "下午六点"], [first, "取消"]):
                    with self.subTest(answer=answer, history=history):
                        at = "2026-12-26 18:00"
                        other = dict(action="add", type="task", title="无关任务", source=answer, start=at, end=at)
                        result = self._shift_preview(answer, history, [other])
                        self.assertEqual(result["rows"], [])
                        self.assertTrue(result["notes"])

    def test_subject_check_uses_user_text_and_actual_record_instead_of_model_claims(self):
        first = "通知日期：2026年12月29日。明天下班前交材料。"
        today = date(2026, 12, 25)
        msg = "明天晚上八点跑步"
        review = NoticeReview(msg, [dict(user=first)], today)
        good = dict(action="add", type="event", title="跑步", source=msg,
                    start="2026-12-26 20:00", end="2026-12-26 21:00")
        unrelated = dict(good, title="聚餐", source="明天晚上八点聚餐")
        self.assertEqual(review.checked([unrelated, good], [], [], "")[0], [good])
        old = event("v", "2026-12-26", "聚餐")
        for action in ("move", "delete"):
            forged = dict(good, action=action, ref=0)
            self.assertEqual(review.checked([forged], [old], [old], "")[0], [])
        move = dict(good, action="move", ref=0)
        original = dict(old, title="跑步")
        self.assertEqual(review.checked([move], [original], [original], "")[0], [move])
        for title in (None, [], " ", "明天", "八点", "晚上八点"):
            with self.subTest(title=title):
                self.assertEqual(review.checked([dict(good, title=title)], [], [], "")[0], [])

    def test_fresh_activity_must_keep_its_date_even_when_source_omits_it(self):
        first = "通知日期：2026年12月29日。明天下班前交材料。"
        with patch("pace.assistant.datetime", FixedNoticeClock):
            msg = "跑步，明天20:00"
            good = dict(action="add", type="event", title="跑步", source="跑步",
                        start="2026-12-26 20:00", end="2026-12-26 21:00")
            other = dict(good, start="2026-12-30 20:00", end="2026-12-30 21:00")
            self.assertEqual(self._shift_preview(msg, [first], [good])["editable"], [0])
            self.assertFalse(self._shift_preview(msg, [first], [other])["editable"])
