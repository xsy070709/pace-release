package com.pace.pace

import android.content.ContentResolver
import android.content.ContentUris
import android.content.ContentValues
import android.provider.CalendarContract.Calendars
import android.provider.CalendarContract.Events
import org.json.JSONArray
import java.util.TimeZone

// Check the captured identity again at the native boundary. A database row
// number alone can be reused and is insufficient for automatic changes.
internal fun verifiedCalendarOriginal(args: Map<*, *>, manualUpdate: Boolean = false): Boolean {
    val id = args["id"] as? String ?: return false
    val marker = args["localMarker"] as? String ?: return false
    val before = args["before"] as? Map<*, *> ?: return false
    if ((id.toLongOrNull() ?: 0L) <= 0 || args["previousId"] != id ||
        !marker.matches(Regex("pace://event/[0-9a-f]{32}")) ||
        listOf("description", "location", "marker", "sourceUid", "zone", "endZone").any { before[it] !is String }) {
        return false
    }
    if (manualUpdate && args["manualOriginalConfirmed"] == true &&
        before["marker"] == "" && before["sourceUid"] == "") return true
    return before["marker"] == marker ||
        (before["marker"] == "" && (before["sourceUid"] as String).isNotBlank())
}

/** Access is limited to calendars selected in the PACE interface. */
class DeviceCalendar(private val resolver: ContentResolver, private val packageName: String) {
    private data class Calendar(val id: Long, val key: String, val label: String, val writable: Boolean)

    private fun available(): List<Calendar> {
        val columns = arrayOf(Calendars._ID, Calendars.CALENDAR_DISPLAY_NAME, Calendars.ACCOUNT_NAME,
            Calendars.ACCOUNT_TYPE, Calendars.NAME, Calendars.CALENDAR_ACCESS_LEVEL)
        val result = mutableListOf<Calendar>()
        val cursor = resolver.query(Calendars.CONTENT_URI, columns,
            "${Calendars.CALENDAR_ACCESS_LEVEL}>=?", arrayOf(Calendars.CAL_ACCESS_READ.toString()), null)
            ?: throw IllegalStateException("无法读取系统日历")
        cursor.use {
            while (it.moveToNext()) {
                val id = it.getLong(0)
                val account = it.getString(2) ?: ""
                val type = it.getString(3) ?: ""
                val name = it.getString(4) ?: ""
                val key = JSONArray(listOf(id, account, type, name)).toString()
                val display = it.getString(1)?.takeIf { value -> value.isNotBlank() } ?: name.ifBlank { "未命名日历" }
                val owner = if (type == android.provider.CalendarContract.ACCOUNT_TYPE_LOCAL) "本机" else account.ifBlank { "本机" }
                val label = listOf(display, owner).distinct()
                    .filter { value -> value.isNotBlank() }.joinToString(" · ")
                result.add(Calendar(id, key, label, it.getInt(5) >= Calendars.CAL_ACCESS_CONTRIBUTOR))
            }
        }
        val duplicates = result.groupingBy { it.label }.eachCount()
        return result.map { if (duplicates.getValue(it.label) > 1) it.copy(label = "${it.label}（日历 ${it.id}）") else it }
    }

    fun calendars(): List<Map<String, Any>> = available().map {
        mapOf("key" to it.key, "label" to it.label, "writable" to it.writable)
    }

    private fun selected(key: String, write: Boolean = false): Calendar {
        val calendar = available().find { it.key == key } ?: throw IllegalStateException("所选日历已不存在")
        if (write && !calendar.writable) throw IllegalStateException("所选日历不可写")
        return calendar
    }

    @JvmOverloads
    fun snapshot(key: String, includeDescription: Boolean = false, includeRemoved: Boolean = false): Map<String, Any> {
        val calendar = selected(key)
        val columns = arrayOf(Events._ID, Events.TITLE, Events.DTSTART, Events.DTEND, Events.EVENT_LOCATION,
            Events.CUSTOM_APP_URI, Events.ALL_DAY, Events.RRULE, Events.RDATE, Events.EXRULE, Events.EXDATE,
            Events.ORIGINAL_ID, Events.ORIGINAL_SYNC_ID, Events.HAS_ATTENDEE_DATA, Events.STATUS,
            Events.UID_2445, Events.EVENT_TIMEZONE, Events.EVENT_END_TIMEZONE) +
            (if (includeDescription) arrayOf(Events.DESCRIPTION) else emptyArray<String>())
        val rows = mutableListOf<Map<String, Any>>()
        val skipped = mutableListOf<Map<String, String>>()
        var skippedPrecision = 0
        val cursor = resolver.query(Events.CONTENT_URI, columns,
            "${Events.CALENDAR_ID}=? AND ${Events.DELETED}=0", arrayOf(calendar.id.toString()), null)
            ?: throw IllegalStateException("无法读取日程")
        cursor.use {
            while (it.moveToNext()) {
                // Keep identity coverage for ALL live rows, including the ones
                // we must not present or edit (series, invitations, invalid dates).
                val identity = mapOf("id" to it.getLong(0).toString(),
                    "sourceUid" to (it.getString(15) ?: ""),
                    "marker" to (it.getString(5)?.takeIf { uri -> uri.startsWith("pace://event/") } ?: ""))
                val unsupported = (7..12).any { index -> !it.isNull(index) && it.getString(index).isNotEmpty() } ||
                    it.getInt(13) != 0 || (!it.isNull(14) && it.getInt(14) == Events.STATUS_CANCELED) ||
                    it.isNull(1) || it.getString(1).isBlank() || it.isNull(2) || it.isNull(3)
                if (unsupported) {
                    skipped.add(identity)
                    continue
                }
                if (it.getInt(6) == 0 && (it.getLong(2) % 60_000L != 0L || it.getLong(3) % 60_000L != 0L)) {
                    skipped.add(identity)
                    skippedPrecision++
                    continue
                }
                val dates = try {
                    DeviceEventDates(it.getInt(6) != 0, it.getLong(2), it.getLong(3))
                } catch (_: IllegalArgumentException) {
                    skipped.add(identity)
                    continue
                }
                rows.add(dates.wire() + mapOf("id" to it.getLong(0).toString(), "title" to it.getString(1),
                    "location" to (it.getString(4) ?: ""), "marker" to (it.getString(5) ?: ""),
                    "sourceUid" to (it.getString(15) ?: ""), "zone" to (it.getString(16) ?: ""),
                    "endZone" to (it.getString(17) ?: "")) +
                    if (includeDescription) mapOf("description" to (it.getString(18) ?: "")) else emptyMap())
            }
        }
        val removed = mutableListOf<Map<String, String>>()
        if (includeRemoved) {
            // A provider may hide deleted events from ordinary callers. In
            // that case return no evidence. Absence is never a deletion.
            resolver.query(Events.CONTENT_URI, arrayOf(Events._ID, Events.UID_2445, Events.CUSTOM_APP_URI, Events.DELETED),
                "${Events.CALENDAR_ID}=? AND ${Events.DELETED}=1", arrayOf(calendar.id.toString()), null)?.use {
                while (it.moveToNext()) {
                    if (it.getInt(3) == 1) removed.add(mapOf("id" to it.getLong(0).toString(),
                        "sourceUid" to (it.getString(1) ?: ""),
                        "marker" to (it.getString(2)?.takeIf { uri -> uri.startsWith("pace://event/") } ?: "")))
                }
            }
        }
        return mapOf("events" to rows, "skipped" to skipped.size, "skippedIdentities" to skipped,
            "skippedPrecision" to skippedPrecision, "removed" to removed)
    }

    private fun values(event: Map<*, *>, previous: DeviceEventDates? = null): ContentValues {
        val title = event["title"] as? String ?: throw IllegalArgumentException("日程标题无效")
        val location = event["location"] as? String ?: ""
        val dates = DeviceEventDates.parse(event)
        require(title.isNotBlank()) { "日程内容无效" }
        return ContentValues().apply {
            put(Events.TITLE, title)
            put(Events.EVENT_LOCATION, location)
            if (event.containsKey("description")) put(Events.DESCRIPTION, event["description"] as String)
            put(Events.DTSTART, dates.start)
            put(Events.DTEND, dates.end)
            put(Events.ALL_DAY, if (dates.allDay) 1 else 0)
            // Do not replace a provider's own zone with the device zone on an edit.
            if (previous?.allDay != dates.allDay) {
                put(Events.EVENT_TIMEZONE, if (dates.allDay) "UTC" else TimeZone.getDefault().id)
                if (previous != null) putNull(Events.EVENT_END_TIMEZONE)
            }
        }
    }

    fun insert(args: Map<*, *>): Map<String, Any> {
        val key = args["calendar"] as? String ?: ""
        val calendar = selected(key, true)
        val marker = args["marker"] as? String ?: ""
        if (!marker.matches(Regex("pace://event/[0-9a-f]{32}"))) throw IllegalArgumentException("日程标识无效")
        val event = args["event"] as? Map<*, *> ?: throw IllegalArgumentException("日程内容无效")
        val matchingIds = mutableListOf<Long>()
        val cursor = resolver.query(Events.CONTENT_URI, arrayOf(Events._ID),
            "${Events.CALENDAR_ID}=? AND ${Events.CUSTOM_APP_URI}=? AND ${Events.DELETED}=0",
            arrayOf(calendar.id.toString(), marker), null) ?: throw IllegalStateException("无法读取系统日历")
        cursor.use { while (it.moveToNext()) matchingIds.add(it.getLong(0)) }
        if (matchingIds.size > 1) throw IllegalStateException("日历中存在重复的步调日程")
        val withDescription = event.containsKey("description")
        val found = snapshot(key, withDescription)["events"] as List<*>
        val matches = found.filter { (it as Map<*, *>)["marker"] == marker }
        if (matchingIds.size != matches.size) throw IllegalStateException("已有步调日程已改变，请重新读取")
        if (matches.size == 1) {
            val existing = matches.single() as Map<*, *>
            if (DeviceEventDates.parse(existing) != DeviceEventDates.parse(event) ||
                listOf("title", "location", "description").any { existing[it] != event[it] })
                throw IllegalStateException("已有步调日程已改变，请重新读取")
            return mapOf("id" to existing["id"]!!)
        }
        val content = values(event).apply {
            put(Events.CALENDAR_ID, calendar.id)
            put(Events.CUSTOM_APP_PACKAGE, packageName)
            put(Events.CUSTOM_APP_URI, marker)
        }
        val uri = resolver.insert(Events.CONTENT_URI, content) ?: throw IllegalStateException("无法写入系统日历")
        return mapOf("id" to ContentUris.parseId(uri).toString())
    }

    // Re-check unfiltered identities immediately before the conditional update.
    // A skipped series may have appeared since the user opened the preview.
    private fun checkIdentity(calendar: Calendar, id: String, old: Map<*, *>, args: Map<*, *>) {
        val previous = args["previousId"] as? String
        val sourceUid = old["sourceUid"] as? String ?: ""
        val marker = args["localMarker"] as? String ?: ""
        val cursor = resolver.query(Events.CONTENT_URI,
            arrayOf(Events._ID, Events.UID_2445, Events.CUSTOM_APP_URI),
            "${Events.CALENDAR_ID}=? AND ${Events.DELETED}=0", arrayOf(calendar.id.toString()), null)
            ?: throw IllegalStateException("无法确认手机日程来源")
        cursor.use {
            while (it.moveToNext()) {
                val other = it.getLong(0).toString()
                if (other == id) continue
                if (other == previous || (sourceUid.isNotEmpty() && it.getString(1) == sourceUid) ||
                    (marker.isNotEmpty() && it.getString(2) == marker)) {
                    throw IllegalStateException("手机日程来源不唯一，请手动核对")
                }
            }
        }
    }

    fun update(args: Map<*, *>) = changeLinked(args, remove = false)
    fun removeLinked(args: Map<*, *>) = changeLinked(args, remove = true)

    private fun changeLinked(args: Map<*, *>, remove: Boolean): Map<String, Any> {
        val calendar = selected(args["calendar"] as? String ?: "", true)
        val id = args["id"] as? String ?: throw IllegalArgumentException("日程标识无效")
        val old = args["before"] as? Map<*, *> ?: throw IllegalArgumentException("日程内容无效")
        val next = if (remove) null else requireNotNull(args["event"] as? Map<*, *>)
        if (remove || old.containsKey("description")) {
            require(verifiedCalendarOriginal(args, manualUpdate = !remove)) { "原件未核实，已停止写入" }
        }
        if (!remove) require(next!!.containsKey("description") == old.containsKey("description"))
        val dates = DeviceEventDates.parse(old)
        checkIdentity(calendar, id, old, args)
        val sourceFields = listOf(Events.EVENT_LOCATION to "location", Events.CUSTOM_APP_URI to "marker",
            Events.UID_2445 to "sourceUid", Events.EVENT_TIMEZONE to "zone", Events.EVENT_END_TIMEZONE to "endZone") +
            if (old.containsKey("description")) listOf(Events.DESCRIPTION to "description") else emptyList()
        val arguments = mutableListOf(id, calendar.id.toString(), old["title"].toString(),
            dates.start.toString(), dates.end.toString(), if (dates.allDay) "1" else "0")
        val sourceCondition = sourceFields.joinToString(" AND ") { (column, field) ->
            val value = old[field] as? String ?: ""
            arguments.add(value)
            if (value.isEmpty()) "($column IS NULL OR $column=?)" else "$column=?"
        }
        val selection = "${Events._ID}=? AND ${Events.CALENDAR_ID}=? AND ${Events.DELETED}=0 AND " +
            "${Events.TITLE}=? AND ${Events.DTSTART}=? AND ${Events.DTEND}=? AND ${Events.ALL_DAY}=? AND " +
            "$sourceCondition AND ${Events.RRULE} IS NULL AND ${Events.RDATE} IS NULL AND ${Events.EXRULE} IS NULL AND " +
            "${Events.EXDATE} IS NULL AND ${Events.ORIGINAL_ID} IS NULL AND ${Events.ORIGINAL_SYNC_ID} IS NULL AND " +
            "${Events.HAS_ATTENDEE_DATA}=0 AND (${Events.STATUS} IS NULL OR ${Events.STATUS}<>${Events.STATUS_CANCELED})"
        val count = if (remove) resolver.delete(Events.CONTENT_URI, selection, arguments.toTypedArray())
            else resolver.update(Events.CONTENT_URI, values(next!!, dates), selection, arguments.toTypedArray())
        if (count != 1)
            throw IllegalStateException("手机日程已变化，请重新同步")
        return mapOf("id" to id)
    }
}
