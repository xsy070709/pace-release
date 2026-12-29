package com.pace.pace

import java.text.SimpleDateFormat
import java.util.Date
import java.util.GregorianCalendar
import java.util.Locale
import java.util.TimeZone

/** Per request. Convert civil dates only for comparing with the Beijing query
 * window; the wire format and the stored dates never acquire a time or zone. */
internal class AssistantDates {
    private val day = Regex("""[0-9]{4}-[0-9]{2}-[0-9]{2}""")
    private val minute = Regex("""[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:00Z""")
    private fun parser(pattern: String, zone: String) = SimpleDateFormat(pattern, Locale.US).apply {
        calendar = GregorianCalendar(TimeZone.getTimeZone(zone), Locale.US).apply {
            gregorianChange = Date(Long.MIN_VALUE)
            isLenient = false
        }
    }
    private val civil = parser("yyyy-MM-dd", "GMT+08:00")
    private val timed = parser("yyyy-MM-dd'T'HH:mm:ss'Z'", "UTC")

    fun boundary(value: String, allDay: Boolean): Long {
        val pattern = if (allDay) day else minute
        val format = if (allDay) civil else timed
        require(pattern.matches(value)) {
            if (allDay) "全天日程请用 YYYY-MM-DD，结束日期不包含当天" else "请使用精确到分钟的 UTC 时间"
        }
        val parsed = try { format.parse(value) } catch (_: java.text.ParseException) { null }
        require(parsed != null && format.format(parsed) == value) { "日程时间无效" }
        return parsed.time
    }

    fun overlaps(item: Map<*, *>, first: Long, stop: Long): Boolean {
        if (item.containsKey("all_day") && item["all_day"] !is Boolean) return false
        val allDay = item["all_day"] == true
        if (allDay && item["type"] != "event") return false
        return try {
            val start = boundary(item["start"] as? String ?: return false, allDay)
            val end = boundary(item["end"] as? String ?: return false, allDay)
            if (item["type"] == "task") start == end && start in first until stop
            else start < end && start < stop && end > first
        } catch (_: IllegalArgumentException) { false }
    }
}

/** Find date instructions in the user's clauses, not in a model's excerpts.
 * One proposal may quote only the title or even another activity. */
internal class AllDayIntent(text: String) {
    private val marker = Regex("""全天(?!候)|\ball[ -]?day\b""", RegexOption.IGNORE_CASE)
    private val field = Regex("""(?:备注|说明|地点|描述|地址|标题|名称)(?:是|为|写|填|改成|改为|[:：])""")
    private val negative = Regex("""(?:取消|并非|不是|不要|不设为|改掉|去掉|不再是)全天|全天(?:改为|改成|转为)(?:定时|非全天)""")
    private val quotes = Regex("""「[^」]*」|“[^”]*”|"[^"]*"|《[^》]*》""")
    private val parts = mutableListOf<String>()

    init {
        // Preserve punctuation inside quoted titles while locating the
        // corresponding clause. A separate location or note is not a command.
        val clean = quotes.replace(text) { m -> m.value.replace(Regex("[，,。；;\\n\\r]"), " ") }
        for (clause in clean.split(Regex("[，,。；;\\n\\r]+"))) {
            val label = field.find(clause)
            val body = (if (label == null) clause else clause.take(label.range.first)).trim()
            if (body.isBlank()) continue
            if (parts.isNotEmpty() && body in listOf("全天", "改为全天", "改成全天")) {
                parts[parts.lastIndex] += body
            } else parts.add(body)
        }
    }

    fun requiresDate(title: String, original: String?): Boolean {
        val names = listOfNotNull(original, title).filter { it.isNotBlank() }.distinct()
        val exact = parts.filter { part -> names.any { part.contains(it, ignoreCase = true) } }
        // Without an identifiable owner, do not use an arbitrary source
        // snippet to waive the requirement in a mixed request.
        return exact.ifEmpty { parts }.any { part ->
            var intent = quotes.replace(part, " ")
            intent = negative.replace(intent, " ")
            for (name in names) {
                if (marker.containsMatchIn(name) && name != "全天" &&
                    (Regex("""\d{1,2}(?:点|:|：)""").containsMatchIn(part) || name.contains("全天候"))) {
                    intent = intent.replace(name, " ", ignoreCase = true)
                }
            }
            marker.containsMatchIn(intent)
        }
    }
}
