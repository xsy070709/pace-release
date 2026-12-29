package com.pace.pace

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

/** Synthetic Beijing wall times. No device, model or network access. */
class NoticeTargetTest {
    private val now = AssistantDates().boundary("2026-12-16", true)
    private fun event(uid: String, title: String, day: Int) = mapOf(
        "uid" to uid, "title" to title, "type" to "event", "all_day" to false,
        "start" to "2026-12-${day}T01:00:00Z", "end" to "2026-12-${day}T01:30:00Z"
    )
    private val first = event("a", "第4组直剪试验", 17)
    private val second = event("b", "第 4 组 直剪试验", 18)
    private val all = listOf(first, second)
    private fun move(uid: String, to: String = "2026-12-20T06:45:00Z", end: String = "2026-12-20T07:15:00Z") =
        JSONObject().put("action", "move").put("uid", uid).put("start", to).put("end", end)
            .put("source", "故意误引第5组和错误日期")
    private fun task(title: String, at: String) =
        JSONObject().put("action", "add").put("type", "task").put("title", title)
            .put("start", at).put("end", at).put("source", "另一组的通知")
    private fun run(text: String, vararg edits: JSONObject, group: String? = null,
                    matching: List<Map<String, Any>> = all) =
        LocalPreview.build(text, all, matching, now, now + 45 * 86400000L,
            JSONObject().put("notes", "已经保存").put("changes", JSONArray(edits.toList())), now, group)

    @Test fun verifyOriginalIncludingRecordsOutsideQueryAndRejectOccupiedDestination() {
        val text = "第4组直剪试验从12月18日09:00改到12月20日14:45–15:15。"
        assertEquals("move", run(text, move("b")).rows.single()["kind"])
        assertTrue(run(text, move("a")).rows.isEmpty())
        assertTrue(run("第4组直剪试验改到12月20日14:45–15:15。", move("b"),
            matching = listOf(second)).rows.isEmpty())
        assertTrue(run("第4组直剪试验由12月17日09:00改到12月18日09:00–09:30。",
            move("a", "2026-12-18T01:00:00Z", "2026-12-18T01:30:00Z")).rows.isEmpty())
        assertTrue(run("第4组直剪试验从12月18日09:00–10:00改到12月20日14:45。", move("b")).rows.isEmpty())
        assertTrue(run(text + text.replace("14:45", "14:50"), move("b")).rows.isEmpty())
    }

    @Test fun crossMonthAndIndependentTaskSurviveWrongOriginalInEitherOrder() {
        val text = "第4组直剪试验从12月17日09:00改到2027年1月6日08:20。各组请在2027年1月5日17:00前上交记录单。"
        fun edit(uid: String) = move(uid, "2027-01-06T00:20:00Z", "2027-01-06T00:50:00Z")
        val add = task("记录单", "2027-01-05T09:00:00Z")
        assertEquals(listOf("move","add"), run(text, edit("a"), add).rows.map { it["kind"] })
        for (plan in listOf(run(text, edit("b"), add), run(text, add, edit("b")))) {
            assertEquals("add",plan.rows.single()["kind"])
            assertTrue(plan.conflicts.isEmpty())
            assertFalse(plan.notes.contains("已经保存"))
        }
    }

    @Test fun knownTeamAndCurrentStatementFilterTasksByTheirOwnDeadline() {
        val a = "甲队请在1月13日11:00前提交设备清单。"
        val b = "乙队请在1月13日12:00前提交设备清单。"
        val early = task("设备清单","2027-01-13T03:00:00Z")
        val right = task("设备清单","2027-01-13T04:00:00Z")
        for (text in listOf(a+b,b+a)) {
            assertTrue(run(text, early, right).rows.isEmpty())
            assertEquals(1,run(text,early,right,group="乙队").rows.single()["id"])
            assertEquals(0,run("我是甲队。$text",early,right,group="乙队").rows.single()["id"])
        }
        val single = "第3组请在12月22日21:00前提交答辩PPT。"
        val ppt = task("答辩PPT", "2026-12-22T13:00:00Z")
        assertTrue(run(single,ppt,group="第2组").rows.isEmpty())
        assertEquals(1,run(single,ppt,group="第三组").rows.size)
        assertTrue(run("各组请在11月31日18:00前提交答辩PPT。",ppt).rows.isEmpty())
    }

    @Test fun relativeDaysUseRequestClockAndNeverGuessCloseOfBusiness() {
        val at = task("材料", "2026-12-17T10:00:00Z")
        assertEquals(1,run("明天下午6:00前提交材料。",at).rows.size)
        assertTrue(run("明天18:30前提交材料。",at).rows.isEmpty())
        assertTrue(run("今天18:00前提交材料。",at).rows.isEmpty())
        assertTrue(run("材料得在明天下班前发，提前一小时喊我。",at).rows.isEmpty())
    }
}
