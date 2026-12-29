package com.pace.pace

import org.json.JSONObject
import java.util.TimeZone

internal data class ReminderPoint(
    val slot: String, val title: String, val target: Long, val lead: Int, val minute: Long
) {
    val at = target - lead * 60_000L
    val key = "$slot:$lead:$target"
}

internal data class ReminderPlan(
    val due: List<ReminderPoint>, val next: Long?, val pending: Int,
    val titles: Map<String, String>, val history: Set<String>, val skipped: Int
) {
    val keep: Set<String> get() = titles.keys
}

/** The Flutter file contains civil minutes since 2026-11-30. Resolve each
 * target in the device zone, then subtract real elapsed reminder minutes. */
internal object ReminderPlanner {
    private const val EPOCH = 1_795_996_800_000L
    private const val DAY = 86_400_000L
    private const val GRACE = 5 * 60_000L

    private fun number(value: Any?): Long? = when (value) {
        is Int -> value.toLong()
        is Long -> value
        else -> null
    }

    fun instant(minutes: Long, zone: TimeZone, original: Long? = null): Long? {
        if (minutes !in -1_060_000_000L..4_190_000_000L) return null
        val wall = EPOCH + minutes * 60_000L
        if (original != null && original + zone.getOffset(original) == wall) return original
        return listOf(wall - DAY, wall, wall + DAY).map {
            wall - zone.getOffset(it)
        }.distinct().filter { it + zone.getOffset(it) == wall }.singleOrNull()
    }

    private fun originals(root: JSONObject): Map<String, Long> {
        val calendars = root.optJSONObject("deviceCalendars") ?: return emptyMap()
        val values = mutableMapOf<String, Long>()
        val ambiguous = mutableSetOf<String>()
        for (key in calendars.keys()) {
            val source = calendars.optJSONObject(key) ?: continue
            for (id in source.keys()) {
                val base = source.optJSONObject(id)?.optJSONObject("base") ?: continue
                val ms = number(base.opt("start")) ?: continue
                if (values.put(id, ms) != null) ambiguous.add(id)
            }
        }
        return values - ambiguous
    }

    // Match readCalendar's personal side of legacy demo workspaces.
    fun personal(file: JSONObject) = if (file.opt("sample") == true) file.optJSONObject("alternate")
        ?: JSONObject().put("data", org.json.JSONArray()) else file

    fun plan(file: JSONObject, zone: TimeZone, now: Long, fired: Set<String>): ReminderPlan {
        val root = personal(file)
        val data = root.getJSONArray("data")
        val originals = originals(root)
        val rows = (0 until data.length()).mapNotNull { data.optJSONObject(it) }
        val counts = rows.groupingBy { number(it.opt("id")) }.eachCount()
        val points = mutableListOf<ReminderPoint>()
        var skipped = 0
        for (row in rows) {
            val lead = number(row.opt("rem")) ?: continue
            if (lead == 0L || row.opt("done") == true) continue
            val id = number(row.opt("id"))
            val title = (row.opt("t") as? String)?.trim()
            if (id == null || id <= 0 || counts[id] != 1 || title.isNullOrEmpty() ||
                lead !in 1L..40320L || listOf("all_day", "done", "task").any {
                    row.has(it) && row.opt(it) !is Boolean
                }) {
                skipped++
                continue
            }
            val unique = mutableSetOf<Long>()
            fun append(kind: String, minute: Long, original: Long? = null) {
                val time = instant(minute, zone, original)
                if (time == null) {
                    skipped++
                } else if (time >= now - GRACE && unique.add(time)) {
                    points.add(ReminderPoint("$kind$id", title, time, lead.toInt(), minute))
                }
            }
            if (row.opt("task") == true) {
                val due = number(row.opt("due"))
                if (due != null && due != 0L) append("t", due)
            }
            val d = number(row.opt("d"))
            if (d != null && row.opt("all_day") != true) {
                val start = number(row.opt("s"))
                val end = number(row.opt("e"))
                if (d !in -740000L..2912200L || start == null || start !in 0..1439L ||
                    end == null || end < start + 15) {
                    skipped++
                } else {
                    append("e", d * 1440 + start, originals[row.optString("device_uid")])
                }
            }
        }
        val history = fired.filterTo(mutableSetOf()) {
            (it.substringAfterLast(':').toLongOrNull() ?: Long.MIN_VALUE) >= now - GRACE
        }
        val actionable = points.filter { it.key !in history }
        val next = actionable.filter { it.at > now }.minOfOrNull { it.at }
        return ReminderPlan(actionable.filter { it.at <= now }, next, actionable.count { it.at > now },
            points.associate { it.key to it.title }, history, skipped)
    }
}
