package com.pace.pace

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.time.Instant

class AllDayPreviewTest {
    private val first = Instant.parse("2026-12-30T16:00:00Z").toEpochMilli() // Dec 31 in Beijing
    private val next = first + 4 * 86400000L
    private fun allDay(a: String = "2026-12-31", b: String = "2027-01-03") =
        JSONObject().put("action", "add").put("type", "event").put("title", "假期")
            .put("all_day", true).put("start", a).put("end", b).put("source", "跨年假期全天")
    private fun timed() = JSONObject().put("action", "add").put("type", "event").put("title", "跨夜")
        .put("start", "2026-12-31T15:30:00Z").put("end", "2026-12-31T16:30:00Z")
    private val original = mapOf("uid" to "e1", "title" to "假期", "type" to "event",
        "all_day" to true, "start" to "2026-12-31", "end" to "2027-01-03",
        "priority" to 3, "loc" to "北楼", "remark" to "合成", "reminder_minutes" to null)
    private fun preview(vararg changes: JSONObject, items: List<Map<*, *>> = emptyList(),
                        text: String = "跨年假期全天，另有跨夜日程和并行会议"): LocalPreview =
        LocalPreview.build(text, items, items, first, next,
            JSONObject().put("changes", JSONArray(changes.toList())))

    @Test fun oneDayAndMultiDayUseExclusiveDatesWithNoMidnightOrSpuriousConflict() {
        for (end in listOf("2027-01-01", "2027-01-03", "2027-01-04")) {
            val result = preview(allDay(b = end), timed(), timed().put("title", "并行"))
            val row = result.rows.first()["after"] as Map<*, *>
            assertEquals(true, row["all_day"])
            assertEquals("2026-12-31", row["start"])
            assertEquals(end, row["end"])
            assertNull(row["reminder_minutes"])
            assertEquals(60L, result.conflicts.single()["minutes"])
            assertEquals(false, (result.rows[1]["after"] as Map<*, *>)["all_day"])
        }
    }

    @Test fun moveKeepsDateKindAndOriginalUnlessBothEndpointsChangeExplicitly() {
        fun edit() = JSONObject().put("action", "move").put("uid", "e1")
        val items = listOf(original)
        val row = preview(edit().put("loc", "南楼"), items = items).rows.single()
        assertEquals(original, row["before"])
        assertEquals(original + ("loc" to "南楼"), row["after"])
        assertEquals("same", preview(allDay(), items = items).rows.single()["kind"])
        val shifted = edit().put("start", "2027-01-01").put("end", "2027-01-04")
        val moved = preview(shifted, allDay("2027-01-01", "2027-01-04"), items = items)
        assertEquals(listOf("move", "same"), moved.rows.map { it["kind"] })
        val convert = timed().put("action", "move").put("uid", "e1").put("all_day", false)
        val result = preview(convert, items = items, text = "假期改成跨夜定时日程")
        assertEquals(false, (result.rows.single()["after"] as Map<*, *>)["all_day"])
        for (bad in listOf(edit().put("all_day", false), edit().put("start", "2027-01-01"),
                edit().put("action", "delete"), edit().put("all_day", "true"))) {
            assertThrows(IllegalArgumentException::class.java) { preview(bad, items = items, text = "删除假期") }
        }
    }

    @Test fun rejectInvalidDatesRangesTypesAndFakeMidnight() {
        val fake = timed().put("source", "假期全天")
            .put("start", "2026-12-30T16:00:00Z").put("end", "2026-12-31T16:00:00Z")
        for (bad in listOf(allDay("2026-12-30"), allDay(b = "2027-01-05"),
                allDay("2026-12-32"), allDay("2026-12-31", "2026-12-31"), allDay(b = "2026-12-30"),
                allDay("2026-12-31T00:00:00Z"), allDay().put("type", "task"),
                allDay().put("all_day", JSONObject.NULL), allDay().put("all_day", "true"),
                timed().put("all_day", true), JSONObject(fake.toString()), fake.put("all_day", false))) {
            assertThrows(bad.toString(), IllegalArgumentException::class.java) {
                preview(bad, text = "假期全天")
            }
        }
    }

    @Test fun dateOnlyQueriesAcrossLeapDaysAndYearBoundaries() {
        val dates = AssistantDates()
        val offset = java.time.ZoneOffset.ofHours(8)
        for (anchor in listOf("2026-12-31", "2024-02-29", "2027-03-14", "2027-11-07")) {
            val day = java.time.LocalDate.parse(anchor)
            val first = day.atStartOfDay().toInstant(offset).toEpochMilli()
            assertEquals(first, dates.boundary(anchor, true))
            for (delta in -5..5) for (length in 1..7) {
                val start = day.plusDays(delta.toLong())
                val end = start.plusDays(length.toLong())
                val item = original + mapOf("start" to start.toString(), "end" to end.toString())
                assertEquals(delta <= 0 && delta + length > 0, dates.overlaps(item, first, first + 86400000L))
            }
        }
        for (bad in listOf("2027-02-29", "2026-00-01", "2026-01-01Z", "0000-01-01", "2026-1-1")) {
            assertThrows(IllegalArgumentException::class.java) { dates.boundary(bad, true) }
        }
        assertFalse(dates.overlaps(original + ("type" to "task"), first, next))
        assertFalse(dates.overlaps(original + ("all_day" to "true"), first, next))
    }

    @Test fun allDayWordsInNamesOrRemarksLeaveTimedMeetingsAlone() {
        val name = "全天候监控例会"
        for (text in listOf("12月31日9点到10点建立全天候监控例会", "12月31日9点到10点建立「全天值守」",
                "9点至10点监控例会，备注：全天有人", "9点到10点监控例会，说明为全天可以咨询",
                "9点到10点监控例会，地点：全天服务大厅", "监控例会不要全天，定在上午9点到10点")) {
            val meeting = timed().put("title", when {
                "全天值守" in text -> "全天值守"
                name in text -> name
                else -> "监控例会"
            }).put("start","2026-12-31T01:00:00Z").put("end","2026-12-31T02:00:00Z")
            val row = preview(meeting, text = text).rows.single()
            assertEquals(text, false, (row["after"] as Map<*, *>)["all_day"])
        }
    }

    @Test fun conversionCannotSubstituteTimedMidnightForADate() {
        val duty = original + mapOf("title" to "值班", "all_day" to false,
            "start" to "2026-12-31T01:00:00Z", "end" to "2026-12-31T02:00:00Z")
        val request = "12月31日值班改成全天"
        val edit = JSONObject().put("action", "move").put("uid", "e1").put("source", "值班")
        for (bad in listOf(JSONObject(edit.toString()),
                edit.put("start", "2026-12-30T16:00:00Z").put("end","2026-12-31T16:00:00Z"))) {
            assertThrows(IllegalArgumentException::class.java) {
                preview(bad, items = listOf(duty), text = request)
            }
        }
        val valid = edit.put("all_day", true).put("start", "2026-12-31").put("end", "2027-01-01")
        val row = preview(valid, items = listOf(duty), text = request).rows.single()
        assertEquals(true, (row["after"] as Map<*, *>)["all_day"])
        assertEquals(duty, row["before"])
    }

    @Test fun truncatedOrForgedSourceCannotDetachAllDayFromItsOwningClause() {
        val meeting = timed().put("title", "例会").put("source","例会")
            .put("start", "2026-12-31T01:00:00Z").put("end", "2026-12-31T02:00:00Z")
        for (request in listOf("12月31日假期全天，上午9点例会", "上午9点例会；12月31日假期全天",
                "12月31日全天假期。上午9点例会")) {
            for (source in listOf("12月31日假期", "假期", "例会", "", request)) {
                val fake = JSONObject(meeting.toString()).put("title","假期").put("source", source)
                for (changes in listOf(listOf(fake, meeting), listOf(meeting, fake))) {
                    val result = preview(*changes.toTypedArray(), text = request)
                    assertEquals("例会", (result.rows.single()["after"] as Map<*, *>)["title"])
                    assertTrue(result.notes.contains("全天") && result.notes.contains("未写入"))
                }
            }
            assertEquals(2, preview(allDay(b = "2027-01-01"), meeting, text = request).rows.size)
        }
    }
}
