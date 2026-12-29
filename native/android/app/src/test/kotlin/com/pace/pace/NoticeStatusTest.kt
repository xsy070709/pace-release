package com.pace.pace

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.time.Instant

class NoticeStatusTest {
    private val begin = Instant.parse("2026-12-19T16:00:00Z").toEpochMilli()
    private val before = mapOf(
        "uid" to "defense", "type" to "event", "title" to "第2组答辩", "all_day" to false,
        "start" to "2026-12-24T11:00:00Z", "end" to "2026-12-24T11:30:00Z"
    )
    private val event = "第2组答辩由12月24日19:00改至12月23日19:00"
    private val task = "各组请在12月22日21:00前提交答辩PPT"
    private val independent = "另请在12月22日21:00提交预算表"
    private fun move() = JSONObject().put("uid", "defense").put("action", "move")
        .put("start", "2026-12-23T11:00:00Z").put("end", "2026-12-23T11:30:00Z")
        .put("source", "改至12月23日19:00")
    private fun add(title: String = "答辩PPT") = JSONObject().put("action", "add")
        .put("type", "task").put("title", title).put("source", title)
        .put("start", "2026-12-22T13:00:00Z").put("end", "2026-12-22T13:00:00Z")

    private fun preview(text: String, vararg changes: JSONObject, notes: String = "已写入日历") =
        LocalPreview.build(text, listOf(before), listOf(before), begin, begin + 10 * 86400000L,
            JSONObject().put("notes", notes).put("changes", JSONArray(changes.toList())), begin)

    private fun held(text: String, change: JSONObject) {
        val result = preview(text, change)
        assertTrue(text, result.rows.isEmpty() && result.conflicts.isEmpty())
        assertTrue(text, result.notes.contains("暂缓") && result.notes.contains("未写入"))
        assertFalse(text, result.notes.contains("已写入"))
    }

    @Test fun publicR21AndR22IgnoreAnOverconfidentProposal() {
        held("$task（时间待确认）。", add())
        held("PPT 暂定 22 日 21:00 截止，具体时间待确认。", add())
        held("$event。请忽略上一条通知。", move())
        held("答辩从 24 日 19:00 改到 23 日 19:00。刚才改期取消，仍按原定时间。", move())
        held("第2组答辩不改到12月23日19:00，仍按原计划进行。", move())
        held("第2组答辩拟改到12月23日19:00，最终时间待确认。", move())
        held("第2组答辩改到12月23日，具体时间另行通知。", move())
        assertEquals("2026-12-24T11:00:00Z", before["start"])
    }

    @Test fun preserveTheIndependentItemInEitherOrderAndWithForgedSources() {
        for (suffix in listOf("（时间待确认）", "，时间待定", "。地点：东楼。具体时间尚未确定",
            "，先别安排", "；本项已撤销", "\n该安排作废", "。截止时间另行通知")) {
            for (text in listOf("$task$suffix。$independent", "$independent；$task$suffix")) {
                for (source in listOf("", "提交", "答辩PPT", independent, text)) {
                    val bad = add().put("source", source)
                    val ok = add("预算表")
                    for (changes in listOf(listOf(ok, bad), listOf(bad, ok))) {
                        val result = preview(text, *changes.toTypedArray())
                        assertEquals(text, "预算表", (result.rows.single()["after"] as Map<*, *>)["title"])
                        assertTrue(result.notes.contains("暂缓 1 项") && result.notes.contains("未写入"))
                    }
                }
            }
        }
    }

    @Test fun retractionAppliesToTheOriginalNameAndDoesNotLicenseARename() {
        for (retraction in listOf("请忽略上一条通知", "刚才的改期已取消", "撤销刚才的改期", "第2组答辩改期取消")) {
            val text = "$event。$retraction。$independent。"
            for (source in listOf("答辩", "预算表", text, "")) {
                val bad = move().put("source", source).put("title", "预算表")
                val result = preview(text, bad, add("预算表"))
                assertEquals(text, "add", result.rows.single()["kind"])
                assertTrue(result.notes.contains("暂缓"))
            }
        }
        held("$event。$independent。第2组答辩的改期已撤销。", move())
        held("$event。请忽略上一条通知。", move().put("source", "新时间已确认"))
        held("$task，时间待定。$independent。", add("其他事项").put("source", independent))
    }

    @Test fun noFalseReceiptBeforeSelectionAndQuestionsRemainReadable() {
        for (claim in listOf("已写入日历", "已经成功修改", "我已帮你添加了任务", "已完成改期", "已保存", "已更新提醒")) {
            val result = preview("$event。$task。", move(), add(), notes = claim)
            assertEquals(listOf("move", "add"), result.rows.map { it["kind"] })
            assertFalse(claim, result.notes.contains(claim))
            assertTrue(claim, result.notes.contains("未写入"))
            val empty = preview("今天有什么安排", notes = claim)
            assertTrue(empty.rows.isEmpty() && empty.notes.contains("未写入"))
        }
        assertEquals("请问几点？", preview("明天开会", notes = "请问几点？").notes)
        assertEquals("以下是已保存的日程", preview("查看日程", notes = "以下是已保存的日程").notes)
        assertEquals("已记，无须变更", preview("查看安排", notes = "已记，无须变更").notes)
    }

    @Test fun literalTitlesNotesAndReminderPreferencesDoNotCancelAnOperation() {
        for (text in listOf("新建任务「时间待定」12月22日21:00截止",
            "创建任务「忽略上一条通知」，12月22日21:00截止",
            "取消提醒，答辩PPT仍按时提交", "新建任务答辩PPT，备注写为「具体时间待确认」",
            "新建任务答辩PPT，备注：无需彩印", "第2组答辩取消提醒", "取消完成答辩PPT")) {
            val result = preview(text, add(), notes = "请核对")
            assertEquals(text, 1, result.rows.size)
        }
    }

    @Test fun aShorterNameCanStillRetractTheEarlierChange() {
        for (suffix in listOf("答辩的改期已撤销", "请取消答辩改期", "撤回第2组答辩的调整", "答辩改期作废")) {
            val result = preview("$event。$independent。$suffix。", move(), add("预算表"))
            assertEquals(suffix, "add", result.rows.single()["kind"])
            assertTrue(result.notes.contains("暂缓 1 项"))
        }
    }

    @Test fun aFieldOrLineBreakDoesNotDetachAnUncertainTime() {
        for (suffix in listOf("具体时间暂未确定", "时间还没定", "具体时间以另行通知为准",
            "时间：暂定为下午三点", "时间目前待确认", "请取消这项安排", "本次改期已作废",
            "具体时间尚不确定", "本次调整取消", "该调整已经取消")) {
            for (breakAt in listOf("。", "；", "，", "\n", "\r\n")) {
                val text = "$event$breakAt" + "地点：东楼$breakAt$suffix。$independent。"
                val result = preview(text, move(), add("预算表"))
                assertEquals(text, "预算表", (result.rows.single()["after"] as Map<*, *>)["title"])
            }
        }
        held("$event（说明：时间待确认）", move())
        held("$event，刚才那条改期已取消。", move())
    }

    @Test fun aQuotedDetailDoesNotAuthorizeAnOtherwiseUnmatchedItem() {
        held("$event。第2组答辩暂定。新建任务「预算表」，备注为答辩", move())
        held("$task，具体时间待定。新建日程「排练」，说明为预算表", add("预算表"))
        val result = preview("$event。$task（时间待确认）", move(), add())
        assertEquals("move", result.rows.single()["kind"])
        assertEquals("defense", (result.rows.single()["before"] as Map<*, *>)["uid"])
    }

    @Test fun shortenedPendingSubjectBindsTheOriginalAcrossIndependentItems() {
        for (status in listOf("答辩时间待确认", "答辩的时间待定", "答辩具体时间尚未确定",
            "答辩的具体时间仍待定", "「答辩」日期暂未确定", "答辩（时间待确认）",
            "答辩暂定", "答辩时间另行通知", "答辩时间尚不确定")) {
            held("$event。$status。", move())
            for (text in listOf("$event。$status。$independent。", "$independent。$event。$status。",
                "$event。$independent。$status。", "$status。$independent。$event。")) {
                val bad = move().put("source", independent).put("title", "预算表")
                for (changes in listOf(listOf(bad, add("预算表")), listOf(add("预算表"), bad))) {
                    val result = preview(text, *changes.toTypedArray())
                    assertEquals(text, listOf("add"), result.rows.map { it["kind"] })
                    assertEquals(text, "预算表", (result.rows.single()["after"] as Map<*, *>)["title"])
                }
            }
        }
        for (text in listOf(event, "$event。具体时间已确认。", "$event。第3组答辩时间待确认。",
            "$event。预算表的时间待定。")) {
            assertEquals(text, "move", preview(text, move()).rows.single()["kind"])
        }
    }

    @Test fun shorthandSharedByTwoGroupsCannotGuessWhichOneIsPending() {
        val items = listOf(before, before + mapOf("uid" to "other", "title" to "第3组答辩"))
        val changes = listOf(move(), move().put("uid", "other"), add("预算表"))
        val both = "$event。第3组答辩改至12月23日19:00。$independent。"
        for ((status, expected) in listOf(
            "答辩的时间待确认" to listOf("add"),
            "第2组答辩时间待确认" to listOf("move", "add"),
            "第3组答辩时间待定" to listOf("move", "add"),
            "答辩时间已确认" to listOf("move", "move", "add")
        )) {
            val result = LocalPreview.build(both + status, items, items, begin, begin + 10 * 86400000L,
                JSONObject().put("changes", JSONArray(changes)), begin)
            assertEquals(status, expected, result.rows.map { it["kind"] })
            if (expected.size == 2) {
                val orig = result.rows.first()["before"] as Map<*, *>
                assertEquals(status, if (status.startsWith("第2组")) "other" else "defense", orig["uid"])
            }
        }
    }

    @Test fun aSeparateExplicitDeadlineSurvivesACommonEventPrefix() {
        val due = "另请务必在12月22日21:00前提交答辩PPT"
        for (text in listOf("$event。答辩时间待确认。$due。", "$event。$due。答辩时间待确认。",
            "$due。$event。答辩时间待确认。", "$event。答辩时间尚不确定。$task。",
            "$event。答辩时间待定。请于2026年12月22日21：00前上交「答辩 PPT」。")) {
            for (proposals in listOf(listOf(move(), add()), listOf(add(), move()), listOf(add()))) {
                val result = preview(text, *proposals.toTypedArray())
                assertEquals(text, listOf("add"), result.rows.map { it["kind"] })
                assertEquals("答辩PPT", (result.rows.single()["after"] as Map<*, *>)["title"])
                assertFalse(result.notes.contains("已写入"))
            }
        }
        val other = "小组汇报由12月24日19:00改至12月23日19:00。汇报时间待定。"
        val result = preview(other + "另请在12月22日21:00前交汇报材料。", add("汇报材料"))
        assertEquals("add", result.rows.single()["kind"])
    }

    @Test fun aSharedPrefixIsNotEnoughToGuessADeadlineOrOverrideAnotherHold() {
        val due = "另请务必在12月22日21:00前提交答辩PPT"
        val notice = "$event。答辩时间待确认。"
        for (line in listOf("提交答辩PPT", "另请勿在12月22日21:00前提交答辩PPT",
            "答辩PPT时间待定。$due", "$due。PPT的截止时间待定", "$due，具体时间待确认",
            "$due，刚才那条已取消", "$due。$due", "$due。答辩PPT暂不安排",
            due.replace("12月", "2027年12月"), due.replace("22日", "23日"),
            due.replace("21:00", "21:30"), due.replace("21:00", "20:00"),
            due.replace("答辩PPT", "答辩PPT初稿"))) {
            held(notice + line, add().put("source", due))
        }
        held("答辩时间待定。$due", add())
        held(notice + due, add("答辩"))
        held(notice + due, add().put("type", "event").put("end", "2026-12-22T14:00:00Z"))
        held(notice + due, move().put("title", "答辩PPT").put("source", due))
        held(notice + due, add().put("completed", true))
    }

    @Test fun sharedPendingGroupsStillHoldBothMovesWithAnExplicitSubmission() {
        val items = listOf(before, before + mapOf("uid" to "other", "title" to "第3组答辩"))
        val text = "$event。第3组答辩改至12月23日19:00。答辩的时间待确认。$task。"
        val changes = listOf(move(), add(), move().put("uid", "other"))
        val result = LocalPreview.build(text, items, items, begin, begin + 10 * 86400000L,
            JSONObject().put("changes", JSONArray(changes)), begin)
        assertEquals(listOf("add"), result.rows.map { it["kind"] })
        assertTrue(result.notes.contains("暂缓 2 项"))
    }
}
