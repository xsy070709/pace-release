package com.pace.pace

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.time.Instant

class NoticeIntervalTest {
    private val data = javaClass.getResourceAsStream("/notice_intervals.json")!!.bufferedReader().use {
        JSONObject(it.readText())
    }
    private val first = Instant.parse(data.getString("now")).toEpochMilli()
    private val original = data.getJSONObject("original")
    private val events = listOf(mapOf(
        "uid" to "original", "type" to "event", "all_day" to false,
        "title" to original.getString("title"), "start" to original.getString("start"),
        "end" to original.getString("end")
    ))

    private fun preview(text: String, changes: List<JSONObject>, note: String = "已经保存",
                        from: Long = first) =
        LocalPreview.build(text, events, events, from, first + 21 * 86400000L,
            JSONObject().put("changes", JSONArray(changes)).put("notes", note), first)

    @Test fun writeClaimsAreNotReceiptsAndQueriesStayIntact() {
        val move = JSONObject().put("action", "move").put("uid", "original")
            .put("start", "2026-12-23T11:00:00Z").put("end", "2026-12-23T11:30:00Z")
        for (key in listOf("claims", "readOnly")) {
            val notes = data.getJSONArray(key)
            for (i in 0 until notes.length()) {
                val note = notes.getString(i)
                val direct = NoticeStatus.previewText(note)
                assertEquals(direct, preview("查询答辩", emptyList(), note).notes)
                if (key == "readOnly") assertEquals(note, direct)
                val result = preview("答辩改到12月23日19:00，持续30分钟", listOf(move), note)
                assertEquals(1, result.rows.size)
                for (answer in listOf(direct, result.notes)) {
                    if (key == "claims") {
                        assertTrue(note, answer.contains("未写入"))
                        assertFalse(note, answer.contains(note))
                    } else {
                        assertTrue(answer == note || answer.contains("未写入") && answer.endsWith("助手说明：$note"))
                    }
                }
            }
        }
    }

    @Test fun localStatusIsIndependentOfModelWording() {
        val text = "答辩改到12月23日19:00，结束于20:00。"
        val move = JSONObject().put("action", "move").put("uid", "original")
            .put("start", "2026-12-23T11:00:00Z").put("end", "2026-12-23T12:00:00Z")
        for (changes in listOf(emptyList(), listOf(move))) {
            val output = preview(text, changes, "搞定啦。")
            assertEquals(changes.size, output.rows.size)
            assertTrue(output.notes.lineSequence().first().contains("未写入"))
            assertFalse(output.notes.contains("搞定"))
            assertEquals("not_written", output.calendarWrite["state"])
            assertEquals(changes.size, output.calendarWrite["editable_count"])
            assertEquals(output.notes.lineSequence().first(), output.calendarWrite["message"])
        }
        assertTrue(NoticeStatus.previewText("搞定啦。", request = text).startsWith("本轮未写入"))
    }

    @Test fun directRepliesAndCheckedRowsUseLocalWriteState() {
        val request = "答辩改到12月23日19:00，20:00散会。"
        val replies = data.getJSONArray("writeReplies")
        for (i in 0 until replies.length()) {
            val (note, keep) = (0..1).map { replies.getJSONArray(i).getString(it) }
            val direct = NoticeStatus.previewText(note, request = request)
            assertTrue(direct.startsWith("本轮未写入日历。"))
            if (keep.isEmpty()) assertFalse(direct.contains(note))
            else assertEquals("本轮未写入日历。\n助手说明：$keep", direct)
            for (m in listOf("00", "30")) {
                val move = JSONObject().put("action", "move").put("uid", "original").put("source", "答辩")
                    .put("start", "2026-12-23T11:00:00Z").put("end", "2026-12-23T12:$m:00Z")
                val output = preview(request, listOf(move), note)
                val count = if (m == "00") 1 else 0
                assertEquals(count, output.editable.size)
                assertEquals("not_written", output.calendarWrite["state"])
                assertEquals(count, output.calendarWrite["editable_count"])
                assertEquals(output.notes.lineSequence().first(), output.calendarWrite["message"])
                if (count == 1 && keep.isNotEmpty()) {
                    assertEquals("本轮仅供预览，未写入日历。\n助手说明：$keep", output.notes)
                } else if (keep.isEmpty()) assertFalse(output.notes.contains(note))
            }
        }
    }

    @Test fun writeRequestsAreNotDowngradedToQueries() {
        val unknown = "一切妥当，想再看一下吗？"
        val query = "查到两条已创建的任务。"
        val writes = data.getJSONArray("writeRequests")
        val reads = data.getJSONArray("readRequests")
        for (i in 0 until writes.length()) {
            val result = preview(writes.getString(i), emptyList(), unknown)
            assertTrue(result.notes.startsWith("本轮未写入日历。"))
            assertFalse(result.notes.contains(unknown))
            assertEquals(0, result.calendarWrite["editable_count"])
        }
        for (i in 0 until reads.length()) {
            assertEquals(query, preview(reads.getString(i), emptyList(), query).notes)
        }
    }

    @Test fun duplicateIsNotAConfirmableChange() {
        val add = JSONObject().put("action", "add").put("title", "答辩").put("type", "event")
            .put("start", original.getString("start")).put("end", original.getString("end"))
        val result = preview("添加答辩，12月24日19:00–19:30。", listOf(add), "已同步到你的日历。")
        assertEquals("same", result.rows.single()["kind"])
        assertEquals(0, result.calendarWrite["editable_count"])
        assertEquals("not_written", result.calendarWrite["state"])
        assertEquals("本轮未写入日历。\n与现有安排一致，无需再次写入。", result.notes)
    }

    @Test fun sharedIntervals() {
        val cases = data.getJSONArray("cases")
        val errors = mutableListOf<String>()
        for (i in 0 until cases.length()) {
            val row = cases.getJSONArray(i)
            val action = row.getString(1)
            val change = JSONObject().put("action", action).put("source", "不可信的模型引文")
                .put("start", row.getString(3)).put("end", row.getString(4))
            if (action == "add") change.put("type", "event").put("title", "彩排")
            else change.put("uid", "original")
            val result = preview(row.getString(2), listOf(change))
            val after = result.rows.singleOrNull()?.get("after") as? Map<*, *>
            val correct = if (row.getBoolean(5)) {
                after?.get("start") == row.getString(3) && after["end"] == row.getString(4)
            } else result.rows.isEmpty() && result.notes.contains("暂缓")
            if (!correct || result.notes.contains("已经保存")) errors += row.getString(0)
        }
        assertEquals(emptyList<String>(), errors)
    }

    @Test fun locationOnlyEditDoesNotBypassAnExplicitReschedule() {
        val move = JSONObject().put("action", "move").put("uid", "original").put("loc", "一楼")
        val unchanged = preview("答辩地点改到一楼。", listOf(move))
        assertEquals("一楼", (unchanged.rows.single()["after"] as Map<*, *>)["loc"])
        val wrong = preview("答辩改到12月23日19:00，持续30分钟。地点改到一楼。", listOf(move))
        assertTrue(wrong.rows.isEmpty() && wrong.notes.contains("暂缓"))
    }

    @Test fun namedAgendaRowsAreCheckedIndependently() {
        val a = "12月23日 19:00-20:00 答辩"
        val b = "12月24日19：00-20：00彩排"
        fun add(name: String, day: Int, minutes: String = "00") = JSONObject()
            .put("action", "add").put("type", "event").put("title", name)
            .put("source", if (name == "答辩") "彩排" else "答辩")
            .put("start", "2026-12-${day}T11:00:00Z").put("end", "2026-12-${day}T12:${minutes}:00Z")
        val first = add("答辩", 23)
        val second = add("彩排", 24)
        for (text in listOf("$a。$b", "$b\n$a")) {
            for (changes in listOf(listOf(first, second), listOf(second, first))) {
                val output = preview(text, changes)
                assertEquals(2, output.calendarWrite["editable_count"])
                assertEquals(changes.map { it["title"] }, output.rows.map { (it["after"] as Map<*, *>)["title"] })
                assertEquals(changes.map { if (it["title"] == "答辩") a else b }, output.rows.map { it["source"] })
            }
            for (wrong in listOf(add("答辩", 23, "15"), add("答辩", 24))) {
                val result = preview(text, listOf(wrong, second))
                assertEquals("彩排", (result.rows.single()["after"] as Map<*, *>)["title"])
            }
        }
        for (tail in listOf("答辩", "答辩第二场", "", "备选", "待定", "收尾", "或者", "彩排",
            "只安排一场", "已作废", "不安排", "通知", "B组讲座")) {
            val text = "$a。12月24日19:00-20:00$tail"
            assertTrue(text, preview(text, listOf(first)).rows.isEmpty())
            if (tail.isNotEmpty() && tail != "彩排") {
                assertTrue(text, preview(text, listOf(first, add(tail, 24))).rows.isEmpty())
            }
        }
        assertTrue(preview("$a？$b？", listOf(first, second)).rows.isEmpty())
        for (label in listOf("设备调试", "实验准备", "选修课")) {
            val text = "$a。" + b.replace("彩排", label)
            assertEquals(2, preview(text, listOf(first, add(label, 24))).rows.size)
        }
        for (extra in listOf("两场二选一", "以上均为备选", "20:30离场", "两条通知均已作废")) {
            for (text in listOf("$a。$b。$extra", "$extra。$a。$b")) {
                assertTrue(text, preview(text, listOf(first, second)).rows.isEmpty())
            }
        }
        for (status in listOf("时间待定", "暂定", "撤回上一条", "取消上一条")) {
            val text = "$a。$b。$status。"
            val result = preview(text, listOf(second, first))
            assertEquals("答辩", (result.rows.single()["after"] as Map<*, *>)["title"])
            assertEquals(a, preview(text, listOf(first)).rows.single()["source"])
            assertTrue(preview(text, listOf(second)).rows.isEmpty())
            assertTrue(preview(text, listOf(first, first)).rows.isEmpty())
        }
    }

    @Test fun agendaTasksNeedTheirOwnDeadline() {
        val a = "12月29日19:00-20:00答辩"
        val b = "12月30日19:00-20:00彩排"
        val cases = data.getJSONArray("agendaTasks")
        for (i in 0 until cases.length()) {
            val row = cases.getJSONArray(i)
            val tail = row.getString(1)
            val task = JSONObject().put("action", "add").put("type", "task")
                .put("title", row.getString(2)).put("source", a)
                .put("start", row.getString(3)).put("end", row.getString(3))
            val result = preview("$a。$b。$tail", listOf(task), from = first - 19 * 86400000L)
            val expected = if (row.getBoolean(4)) listOf(tail) else emptyList()
            assertEquals(row.getString(0), expected, result.rows.map { it["source"] })
            assertEquals("not_written", result.calendarWrite["state"])
            assertEquals(expected.size, result.calendarWrite["editable_count"])
        }
    }

    @Test fun taskCannotBypassAnAgendaChoiceOrReplaceAMissingEvent() {
        val a = "12月29日19:00-20:00答辩"
        val b = "12月30日19:00-20:00彩排"
        val due = "12月28日21:00前提交报告"
        fun add(title: String, day: Int, task: Boolean = false, hour: Int = 11) =
            JSONObject().put("action", "add").put("type", if (task) "task" else "event")
                .put("title", title).put("source", b)
                .put("start", "2026-12-${day}T$hour:00:00Z")
                .put("end", "2026-12-${day}T${if (task) hour else hour + 1}:00:00Z")
        val first = add("答辩", 29)
        val second = add("彩排", 30)
        val wrong = add("彩排", 30, true)
        val report = add("报告", 28, true, 13)
        val materials = add("答辩材料", 28, true, 13)
        val line = due.replace("报告", "答辩材料")
        for (mark in listOf("?", "？")) {
            val result = preview("$a。$b$mark", listOf(wrong))
            assertTrue(result.rows.isEmpty())
            assertEquals("not_written", result.calendarWrite["state"])
        }
        for ((tail, changes, quotes) in listOf(
            Triple("", listOf(first, wrong), emptyList()),
            Triple("", listOf(first, wrong, second), listOf(a, b)),
            Triple(due, listOf(first, report, second), listOf(a, due, b)),
            Triple(due, listOf(second, report, first, add("提交报告", 28, true, 13)), listOf(b, a)),
            Triple(due, listOf(report, add("报告", 28, true, 13)), emptyList()),
            Triple(due, listOf(add("报告", 28, true, 13).put("completed", true)), emptyList()),
            Triple("两场二选一。" + due, listOf(first, wrong, report), listOf(due)),
            Triple("撤回上一条。" + due, listOf(wrong, report, first), listOf(due, a)),
            Triple("时间待定。" + line, listOf(first, second, materials), listOf(a, line)),
            Triple("撤回上一条。" + line, listOf(materials, second, first), listOf(line, a))
        )) {
            for ((plan, expected) in listOf(changes to quotes, changes.reversed() to quotes.reversed())) {
                val result = preview("$a。$b。$tail", plan)
                assertEquals(expected, result.rows.map { it["source"] })
                assertEquals("not_written", result.calendarWrite["state"])
                assertEquals(expected.size, result.calendarWrite["editable_count"])
            }
        }
    }

    @Test fun agendaWithThreeRowsNeedsMatchingProposals() {
        val names = listOf("答辩", "彩排", "组会")
        val lines = names.mapIndexed { i, t -> "12月${23 + i}日19:00-20:00$t" }
        val plan = (names + "大会").mapIndexed { i, t -> JSONObject()
            .put("action", "add").put("type", "event").put("title", t).put("source", lines[0])
            .put("start", "2026-12-${23 + i}T11:00:00Z").put("end", "2026-12-${23 + i}T12:00:00Z")
        }
        for (size in listOf(2, 4)) {
            assertTrue(preview(lines.joinToString("。"), plan.take(size)).rows.isEmpty())
        }
        val text = listOf(lines[0], lines[1], "撤回上一条", lines[2]).joinToString("。")
        val output = preview(text, plan.take(3).reversed())
        assertEquals(listOf(lines[2], lines[0]), output.rows.map { it["source"] })
        assertEquals(2, output.calendarWrite["editable_count"])
        val active = preview(text, listOf(plan[2], plan[0]))
        assertEquals(listOf(lines[2], lines[0]), active.rows.map { it["source"] })
        assertTrue(preview(text, plan.take(1)).rows.isEmpty())
    }

    @Test fun groupMeetingMinutesAreNotATeamNumber() {
        val a = "12月23日19:00-20:30组会"
        val b = "12月24日19:00-20:00彩排"
        val meeting = JSONObject().put("action", "add").put("type", "event")
            .put("title", "组会").put("start", "2026-12-23T11:00:00Z").put("end", "2026-12-23T12:30:00Z")
        val rehearsal = JSONObject().put("action", "add").put("type", "event")
            .put("title", "彩排").put("start", "2026-12-24T11:00:00Z").put("end", "2026-12-24T12:00:00Z")
        assertEquals(2, preview("$a；$b", listOf(meeting, rehearsal)).rows.size)
        val other = a.replace("组会", "第2组组会")
        assertTrue(preview("我是第1组。$other", listOf(meeting)).rows.isEmpty())
    }

    @Test fun keepIndependentTaskWithEitherOrder() {
        val moves = listOf("答辩改到12月23日19:00–19:30", "答辩改到12月23日19:00，持续30分钟",
            "答辩改到12月23日19:00，19:30结束", "答辩改到12月23日19:00，答辩历时30分钟",
            "答辩改到12月23日19:00，12月24日20:00结束")
        val due = "12月22日21:00前提交报告"
        val wrong = JSONObject().put("action", "move").put("uid", "original")
            .put("start", "2026-12-23T11:00:00Z").put("end", "2026-12-23T12:00:00Z")
            .put("source", due)
        val task = JSONObject().put("action", "add").put("type", "task").put("title", "报告")
            .put("start", "2026-12-22T13:00:00Z").put("end", "2026-12-22T13:00:00Z")
            .put("source", "答辩")
        for (move in moves) for (text in listOf("$move。$due", "$due。$move")) {
            for (changes in listOf(listOf(wrong, task), listOf(task, wrong))) {
                val result = preview(text, changes)
                val row = result.rows.single()
                assertEquals(changes.indexOf(task), row["id"])
                assertEquals("报告", (row["after"] as Map<*, *>)["title"])
                assertFalse(result.notes.contains("已经保存"))
            }
        }
    }
}
