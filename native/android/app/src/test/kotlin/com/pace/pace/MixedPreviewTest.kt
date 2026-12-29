package com.pace.pace

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.time.Instant

class MixedPreviewTest {
    private val original = "For synthetic test only: delete task QA-BATCH-B and event QA-BATCH-E. " +
        "Update task QA-BATCH-A location to QA-Updated and description to Edited-test. " +
        "Create a manual countdown QA-CD for December 30 2026. Show preview before applying."
    private val start = "2026-12-28T01:00:00Z"
    private val first = Instant.parse(start).toEpochMilli()
    private val items = listOf("A","B","E").map { id ->
        mapOf("uid" to id, "title" to "QA-BATCH-$id", "type" to if (id == "E") "event" else "task",
            "start" to start, "end" to if (id == "E") "2026-12-28T02:00:00Z" else start,
            "all_day" to false, "loc" to "QA", "remark" to "Synthetic")
    }
    private fun delete(id: String) = JSONObject().put("action", "delete").put("uid", id)
    private val edit = JSONObject().put("action", "move").put("uid", "A").put("loc", "QA-Updated")
        .put("remark", "Edited-test")
    private val add = JSONObject().put("action", "add").put("type", "task").put("title", "QA-CD")
        .put("start", start).put("end", start)

    private fun preview(text: String, vararg changes: JSONObject) = LocalPreview.build(
        text, items, items, first, first + 86400000,
        JSONObject().put("notes", "已删除").put("changes", JSONArray(changes.toList()))
    )

    @Test fun noPartialRowsWhenTheModelOmitsPartOfTheMixedRequest() {
        val before = items.map { it.toMap() }
        for (changes in listOf(listOf(delete("B"), delete("E"), edit, add),
                listOf(edit, add, delete("B")), listOf(delete("E")), listOf(edit), listOf(add), emptyList())) {
            val result = preview(original, *changes.toTypedArray())
            assertTrue(result.notes.contains("分批") && result.notes.contains("倒数日"))
            assertTrue(result.notes.contains("未写入") && !result.notes.contains("已删除"))
            assertTrue(result.rows.isEmpty() && result.conflicts.isEmpty())
        }
        assertEquals(before, items)
    }

    @Test fun separateRequestsStillRequireAuthorizationAndRealIds() {
        val two = preview("delete QA-BATCH-B,delete QA-BATCH-E", delete("B"), delete("E"))
        assertEquals(listOf("delete", "delete"), two.rows.map { it["kind"] })
        assertTrue(two.notes.contains("再次确认"))
        val modified = preview("Update QA-BATCH-A location to QA-Updated", edit)
        val after = modified.rows.single()["after"] as Map<*, *>
        assertEquals("QA-Updated", after["loc"])
        assertEquals("Edited-test", after["remark"])
        assertEquals("QA", items[0]["loc"])
        for (text in listOf("查看QA-BATCH-B", "不要删除QA-BATCH-B", "删除QA-BATCH-B？",
                "历史：删除QA-BATCH-B", "删除QA-BATCH-B，删除QA-BATCH-B")) {
            assertThrows(IllegalArgumentException::class.java) { preview(text, delete("B")) }
        }
        assertThrows(IllegalArgumentException::class.java) { preview("删除QA-BATCH-B", delete("A")) }
    }

    @Test fun completionAloneCannotHideTheRequestedDeletion() {
        for (text in listOf("删除任务B，并完成任务A", "删除任务B，并将任务A标为完成", "删除任务B，取消完成任务A",
                "delete task B and mark task A completed", "delete B and reopen A", "先完成任务A，再删除任务B",
                "删除任务B，并把任务A标为未完成", "删除任务B，A已办结")) {
            for (state in listOf(true, false)) {
                val onlyEdit = JSONObject().put("action", "move").put("uid", "A").put("completed", state)
                val result = preview(text, onlyEdit)
                assertTrue(text, result.rows.isEmpty() && result.notes.contains("分批"))
            }
        }
        val single = JSONObject().put("action", "move").put("uid", "A").put("completed", true)
        assertEquals(true, (preview("完成任务A", single).rows.single()["after"] as Map<*, *>)["completed"])
    }
}
