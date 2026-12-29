package com.pace.pace

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.time.Instant

class LocalPreviewTest {
    @Test fun conversationReturnsActualQueryAndNoWritableRowsForAmbiguousCancellation() {
        val text = "这周课程甲和课程乙的日程取消"
        val events = listOf(
            entry("e1", "课程甲"),
            entry("e2", "课程甲"),
            entry("e3", "课程乙"),
            entry("e4", "其他日期") + mapOf(
                "start" to "2027-03-08T01:00:00Z", "end" to "2027-03-08T02:00:00Z"
            )
        )
        fun run(request: String, uid: String?): Map<String, Any?> {
            val tool = JSONObject().put("function", JSONObject()
                .put("parameters", JSONObject().put("properties", JSONObject()).put("required", JSONArray())))
            val steps = ArrayDeque(listOf(
                JSONObject().put("query_again", JSONObject().put("first", "2027-03-01").put("last", "2027-03-07"))
                    .put("notes", "").put("changes", JSONArray()),
                JSONObject().put("query_again", JSONObject.NULL).put("notes", "已删除")
                    .put("changes", JSONArray().apply {
                        if (uid != null) put(JSONObject().put("action", "delete").put("uid", uid)
                            .put("source", "这周课程甲和课程乙的日程取消"))
                    })
            ))
            return CalendarAgentLoop.run(request, events, null, 1803861000000L,
                JSONArray().put(JSONObject().put("content", "rules")), tool, { _, _ -> }) {
                JSONObject().put("content", steps.removeFirst().toString())
            }
        }
        for (request in listOf(text, "引用：删除课程甲", "不要取消课程甲")) {
            val result = run(request, "e2")
            assertEquals(true, result["calendar_review"])
            assertEquals(emptyList<Any>(), result["rows"])
            assertEquals(emptyList<Any>(), result["editable"])
            val query = result["calendar_query"] as Map<*, *>
            assertEquals(listOf("e1", "e2", "e3"), query["uids"])
            assertEquals("2027-03-07", query["last"])
        }
        val read = run("这周有没有冲突", null)
        assertEquals(emptyList<Any>(), read["editable"])
        assertTrue(read.containsKey("calendar_query"))
        assertFalse(read.containsKey("calendar_review"))
    }

    @Test fun sharedDeletionCases() {
        val fixture = javaClass.getResourceAsStream("/deletion_cases.json")!!.bufferedReader().use {
            JSONObject(it.readText())
        }
        val titles = fixture.getJSONObject("titles")
        val items = titles.keys().asSequence().map { entry(it, titles.getString(it)) }.toList()
        assertEquals(start, fixture.getString("start"))
        val cases = fixture.getJSONArray("cases")
        val errors = mutableListOf<String>()
        for (i in 0 until cases.length()) {
            val row = cases.getJSONArray(i)
            val text = row.getString(0)
            val uid = row.getString(1)
            val expected = row.getBoolean(2)
            val now = Instant.parse(row.optString(3, fixture.getString("now"))).toEpochMilli()
            val plan = JSONObject().put("changes", JSONArray().put(request("delete", uid)))
            val result = try {
                LocalPreview.build(text, items, items, first, first + 86400000, plan, now)
            } catch (_: IllegalArgumentException) { null }
            if ((result != null) != expected) errors.add("$i/$uid $text")
            if (result != null) {
                val candidate = result.rows.single()
                assertEquals("delete", candidate["kind"])
                assertEquals(items.single { it["uid"] == uid }, candidate["before"])
                assertEquals(text, candidate["source"])
                assertNull(candidate["after"])
            }
        }
        assertEquals(emptyList<String>(), errors)
    }

    @Test fun ambiguousPrefixCannotBeResolvedByModelUid() {
        val records = listOf(entry("t1"),entry("e2","任务检查图纸"))
        for (id in listOf("t1","e2")) {
            assertThrows(IllegalArgumentException::class.java) {
                preview(request("delete",id), text="删除任务检查图纸", matching=records)
            }
        }
    }

    private val first = Instant.parse("2027-03-01T00:00:00Z").toEpochMilli()
    private val start = "2027-03-01T01:00:00Z"
    private val end = "2027-03-01T02:00:00Z"
    private fun entry(id: String, name: String = "检查图纸") = mapOf(
        "uid" to id, "type" to if (id.startsWith("t")) "task" else "event",
        "title" to name, "start" to start, "end" to if (id.startsWith("t")) start else end,
        "loc" to "北楼", "remark" to "带纸笔", "reminder_minutes" to null,
        "priority" to 4, "all_day" to false
    ) + if (id.startsWith("t")) mapOf("completed" to true) else emptyMap()

    private fun request(action: String, id: String) =
        JSONObject().put("action", action).put("uid", id).put("source", "模型文本")

    private fun add(name: String, task: Boolean = false) =
        JSONObject().put("action", "add").put("title", name)
            .put("type", if (task) "task" else "event")
            .put("start", start).put("end", if (task) start else end)
            .put("loc", "北楼").put("remark", "带纸笔")

    private fun preview(vararg changes: JSONObject, text: String = "请删除检查图纸",
                        matching: List<Map<*, *>> = listOf(entry("e1")),
                        all: List<Map<*, *>> = matching): LocalPreview =
        LocalPreview.build(text, all, matching, first, first + 86400000,
            JSONObject().put("notes", "已删除").put("changes", JSONArray(changes.toList())))

    @Test fun deletionIsOnlyAnExactCandidateForBothKinds() {
        for (id in listOf("e1", "t1")) {
            val original = entry(id)
            val text = "请删除2027年3月1日的${if (id == "t1") "任务" else "日程"}“检查图纸”，保留其他安排。"
            val result = preview(request("delete", id), text = text, matching = listOf(original))
            val row = result.rows.single()
            assertEquals("delete", row["kind"])
            assertEquals(original, row["before"])
            assertNull(row["after"])
            assertEquals(text, row["source"])
            assertFalse(result.notes.contains("已删除"))
            assertTrue(result.conflicts.isEmpty())
        }
    }

    @Test fun noDeleteOnNegationAmbiguityFieldRemovalOrNamePrefix() {
        for (text in listOf("不要删除检查图纸", "取消删除检查图纸", "暂时删除检查图纸", "删除检查图纸？",
            "删除它", "检查图纸改期", "删除检查图纸的说明", "删除地点检查图纸", "删除检查图纸附件",
            "删除复核清单，检查图纸保留", "如果需要就删除检查图纸", "撤销上次改期，删除检查图纸",
            "删除任务检查图纸", "删除2027-03-02的日程检查图纸", "删除3月2日检查图纸")) {
            assertThrows(text, IllegalArgumentException::class.java) { preview(request("delete","e1"), text = text) }
        }
    }

    @Test fun deletionUsesBeijingDayAcrossUtcMidnight() {
        val record = entry("t1") + mapOf("start" to "2027-03-01T16:30:00Z", "end" to "2027-03-01T16:30:00Z")
        val valid = preview(request("delete", "t1"), text = "删除3月2日的任务检查图纸", matching = listOf(record))
        assertEquals("delete", valid.rows.single()["kind"])
        assertThrows(IllegalArgumentException::class.java) {
            preview(request("delete", "t1"), text = "删除3月1日的任务检查图纸", matching = listOf(record))
        }
    }

    @Test fun duplicateOutsideQueryAndWrongUidOrTypeBlocked() {
        val original = entry("e1")
        val deletion = request("delete", "e1")
        for (other in listOf(entry("t2"," 检查 图纸 "),entry("e1","别的事项"))) {
            assertThrows(IllegalArgumentException::class.java) { preview(deletion, all = listOf(original, other)) }
        }
        assertThrows(IllegalArgumentException::class.java) { preview(deletion, matching = emptyList(), all = listOf(original)) }
        assertThrows(IllegalArgumentException::class.java) { preview(request("delete","e8")) }
        assertThrows(IllegalArgumentException::class.java) { preview(request("delete","e1").put("type","task")) }
        assertThrows(IllegalArgumentException::class.java) { preview(request("delete","e1").put("title","图纸")) }
        assertThrows(IllegalArgumentException::class.java) { preview(deletion, deletion) }
        assertThrows(IllegalArgumentException::class.java) { preview(deletion, request("move","e1")) }
        assertThrows(IllegalArgumentException::class.java) { preview(deletion, matching=listOf(original+("all_day" to true))) }
    }

    @Test fun batchesAndDuplicateAdditions() {
        for (task in listOf(true, false)) {
            val a = add("甲", task)
            val rows = preview(a,add("乙", task),add("丙", task),a, matching = emptyList()).rows
            assertEquals(listOf(0,1,2,3), rows.map { it["id"] })
            assertEquals(listOf("add","add","add","same"), rows.map { it["kind"] })
            for (row in rows) {
                val after = row["after"] as Map<*, *>
                assertEquals("北楼", after["loc"])
                assertEquals("带纸笔", after["remark"])
            }
        }
    }

    @Test fun additionsNeverDuplicateMovesInEitherOrder() {
        for (task in listOf(false, true)) {
            val uid = if (task) "t1" else "e1"
            val source = entry(uid) + mapOf("start" to "2027-03-01T03:00:00Z",
                "end" to if (task) "2027-03-01T03:00:00Z" else "2027-03-01T04:00:00Z")
            val move = request("move", uid).put("start", start).put("end", if (task) start else end)
            val copy = add("检查图纸", task)
            for (firstMove in listOf(false, true)) {
                val pair = if (firstMove) arrayOf(move, copy) else arrayOf(copy, move)
                val plan = preview(*pair, add("另外一项", true), matching = listOf(source))
                assertEquals(listOf(0, 1, 2), plan.rows.map { it["id"] })
                val changed = plan.rows.filter { it["kind"] != "same" }
                assertEquals(listOf("move", "add"), changed.map { it["kind"] })
                assertEquals(uid, (changed.first()["after"] as Map<*, *>)["uid"])
                assertTrue(plan.conflicts.isEmpty())
            }
        }
    }

    @Test fun onlyTheExactDuplicateIsHeld() {
        val source = entry("e1")
        val later = add("检查图纸").put("start", "2027-03-01T03:00:00Z").put("end", "2027-03-01T04:00:00Z")
        val plan = preview(add("检查图纸"), add("检查图纸", true), later, later, matching = listOf(source))
        assertEquals(listOf("same", "add", "add", "same"), plan.rows.map { it["kind"] })
        assertTrue(plan.conflicts.isEmpty())
    }

    @Test fun optionalFieldsSupportEditingClearingAndPreservingDisabledReminder() {
        for (id in listOf("e1","t1")) {
            val original = entry(id)
            val changed = request("move", id).put("loc","南楼").put("remark","带电脑")
            val edited = preview(changed, matching=listOf(original)).rows.single()["after"] as Map<*, *>
            assertEquals(original + mapOf("loc" to "南楼","remark" to "带电脑"), edited)
            val clear = request("move", id).put("loc","").put("remark","")
            val cleared = preview(clear, matching=listOf(edited)).rows.single()["after"] as Map<*, *>
            assertEquals(original + mapOf("loc" to "", "remark" to ""), cleared)
            assertEquals("same",preview(clear, matching=listOf(cleared)).rows.single()["kind"])
            assertEquals("带纸笔",original["remark"])
        }
    }

    @Test fun deletesDoNotBecomeConflictsOrNullPointerExceptions() {
        val changes = preview(request("delete","e1"),add("新日程"),add("新日程"),add("新任务",true),
            matching = listOf(entry("e1"),entry("e2","原日程")))
        assertEquals(listOf("delete","add","same","add"), changes.rows.map { it["kind"] })
        assertEquals(listOf("新日程","原日程"), changes.conflicts.single()["titles"])
        assertEquals(60L,changes.conflicts.single()["minutes"])
    }

    @Test fun invalidFieldsAndOutOfRangeChangesAreRejected() {
        for ((field, value) in mapOf("remark" to JSONObject.NULL, "loc" to 9, "priority" to 7,
                "reminder_minutes" to -1, "completed" to true, "type" to "task", "action" to "wipe")) {
            assertThrows(IllegalArgumentException::class.java) { preview(request("move","e1").put(field,value)) }
        }
        assertThrows(IllegalArgumentException::class.java) { preview(request("move","e1").put("end",end)) }
        assertThrows(IllegalArgumentException::class.java) { preview(add("越界").put("end","2027-03-02T01:00:00Z")) }
        assertThrows(IllegalArgumentException::class.java) { preview(*Array(41){add("多项")}) }
    }
}
