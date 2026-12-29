package com.pace.pace

import java.text.SimpleDateFormat
import java.util.Date
import java.util.GregorianCalendar
import java.util.Locale
import java.util.TimeZone

/** CalendarContract uses UTC midnight for both all-day boundaries.
 * Do not send that encoding to the UI as a local time. */
internal data class DeviceEventDates(val allDay: Boolean, val start: Long, val end: Long) {
    init {
        val unit = if (allDay) 86_400_000L else 60_000L
        require(start >= -62135596800000L && end <= 253402300799999L &&
            end > start && end - start >= 900_000L && start % unit == 0L && end % unit == 0L) {
            "日程起止时间无效"
        }
    }

    fun wire(): Map<String, Any> {
        if (!allDay) return mapOf("start" to start, "end" to end)
        val fmt = formatter()
        return mapOf("allDay" to true, "start" to fmt.format(Date(start)), "end" to fmt.format(Date(end)))
    }

    companion object {
        private fun formatter() = SimpleDateFormat("yyyy-MM-dd", Locale.US).apply {
            calendar = GregorianCalendar(TimeZone.getTimeZone("UTC"), Locale.US).apply {
                gregorianChange = Date(Long.MIN_VALUE)
                isLenient = false
            }
        }

        fun parse(item: Map<*, *>): DeviceEventDates {
            require(!item.containsKey("allDay") || item["allDay"] is Boolean)
            val allDay = item["allDay"] == true
            fun millis(value: Any?): Long {
                if (!allDay) {
                    require(value is Int || value is Long)
                    return (value as Number).toLong()
                }
                require(value is String && value.matches(Regex("[0-9]{4}-[0-9]{2}-[0-9]{2}")))
                val fmt = formatter()
                val instant = try { fmt.parse(value) } catch (_: java.text.ParseException) { null }
                require(instant != null && fmt.format(instant) == value) { "全天日程日期无效" }
                return instant.time
            }
            return DeviceEventDates(allDay, millis(item["start"]), millis(item["end"]))
        }
    }
}
