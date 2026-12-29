package com.pace.pace

import org.json.JSONArray
import org.json.JSONObject
import java.text.SimpleDateFormat
import java.util.Locale
import java.util.TimeZone
import java.util.UUID

private typealias Entry = Map<*, *>
private typealias PreviewRow = Map<String, Any?>

/** Validates proposals only. The shared Flutter client owns selection, re-checks and persistence. */
internal data class LocalPreview(
    val notes: String,
    val rows: List<PreviewRow>,
    val conflicts: List<PreviewRow>,
    val needsCalendarReview: Boolean = false
) {
    // Derive the transport state from validated, editable rows, never the
    // model proposal count or a status embedded in model-authored notes.
    val editable = rows.filter { it["kind"] != "same" }.map { it["id"] }
    val calendarWrite = mapOf("state" to "not_written", "editable_count" to editable.size,
        "message" to NoticeStatus.message(editable.isNotEmpty()))

    fun reply() = mapOf("notes" to notes, "rows" to rows, "editable" to editable,
        "conflicts" to conflicts, "range" to null, "calendar_write" to calendarWrite) +
        if (needsCalendarReview) mapOf("calendar_review" to true) else emptyMap()

    private class DeleteNeedsReview(message: String) : IllegalArgumentException(message)

    companion object {
        private val utc = Regex("""\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:00Z""")
        private val spaces = Regex("""[\s\p{Z}]+""")
        private const val verb = "(?:删除|删掉|移除|清除|delete)"
        private val direct = Regex("$verb(.+)")
        private val reversed = Regex("[把将](.+)$verb")
        private val move = Regex("移动(.+)")
        private val polite = Regex("^(?:请|麻烦)?(?:帮我)?")
        private val separators = Regex("[，,；;]")
        private val breakLine = Regex("[\\r\\n\\u2028\\u2029]")
        private val targetPrefix = Regex(
            """(?:(今天|明天|后天|昨天|(?:[0-9]{4}年)?[0-9]{1,2}月[0-9]{1,2}[日号]|""" +
            """[0-9]{4}-[0-9]{1,2}-[0-9]{1,2})的?)?(任务|日程|活动|事项)?"""
        )
        private val quotes = listOf("“”", "「」", "『』", "\"\"", "''", "")
        private val offsets = mapOf("今天" to 0, "明天" to 1, "后天" to 2, "昨天" to -1)
        private val beijing = TimeZone.getTimeZone("GMT+08:00")
        private val digits = Regex("[0-9]+")
        private fun norm(s: String) = s.lowercase(Locale.ROOT).replace(spaces, "")

        // A model may omit a deletion or translate a countdown into a task.
        // Hold the whole mixed turn. A substring never authorizes a change.
        private val deletionWord = Regex("""删除|删掉|移除|清除|\b(?:delete|remove)\b""", RegexOption.IGNORE_CASE)
        private val otherChange = Regex(
            """(?:^|[，,。；;！!？?、：:\n]|并且?|然后|同时|还要|再|接着|以及|且)\s*(?:请|帮我|再|先|另|同时|并){0,4}""" +
            """(?:修改|更新|调整|改期|更改|创建|新建|添加|新增|清空|设置|改为|改到|(?:把|将).{1,60}改|(?:取消)?完成|(?:取消)?勾选|恢复未完成|(?:把|将)?.{0,60}标(?:记)?为(?:未|已)?完成)|""" +
            """(?:^|[\s,;:.])(?:add|create|edit|update|reschedule|change|clear|mark|reopen|complete|uncomplete|uncheck)\b""", RegexOption.IGNORE_CASE
        )
        private val countdown = Regex("""倒数日|倒计时|\bcountdown\b""", RegexOption.IGNORE_CASE)
        private val calendarKind = Regex("""任务|日程|活动|\b(?:task|event)s?\b""", RegexOption.IGNORE_CASE)

        private fun batchGuidance(text: String, changes: JSONArray): LocalPreview? {
            if (!deletionWord.containsMatchIn(text)) return null
            val separate = countdown.containsMatchIn(text)
            // The model may send only a status edit under an unexpected
            // wording. A completion bit is evidence of a distinct task action.
            val status = (0 until changes.length()).any {
                val change = changes.optJSONObject(it)
                change?.optString("action") == "move" && change.has("completed")
            }
            val split = Regex("""[，,；;。\n]|并|然后|再|\band\b""", RegexOption.IGNORE_CASE).containsMatchIn(text)
            if (!(status && split) && !otherChange.containsMatchIn(text) &&
                !(separate && calendarKind.containsMatchIn(text))) return null
            val notes = NoticeStatus.message(false) + "\n删除和其他变更请分批预览。确要删除时逐项写删除和完整名称，" +
                "勾选后再次确认。新增、状态变更、修改或清空字段请另发。" +
                if (separate) "倒数日请单独发送「新建倒数日 名称 YYYY-MM-DD」。" else ""
            return LocalPreview(notes, emptyList(), emptyList())
        }

        private fun targetMatches(target: String, entry: Entry, now: Long): Boolean {
            val name = norm(entry["title"] as? String ?: "")
            if (name.isEmpty()) return false
            val prefix = quotes.firstNotNullOfOrNull { pair ->
                val suffix = if (pair.isEmpty()) name else "${pair.first()}$name${pair.last()}"
                if (target.endsWith(suffix)) targetPrefix.matchEntire(target.removeSuffix(suffix)) else null
            } ?: return false
            val (day, kind) = prefix.destructured
            if (kind in listOf("任务", "日程", "活动") && (kind == "任务") != (entry["type"] == "task")) return false
            if (day.isEmpty()) return true
            val raw = entry["start"] as? String ?: return false
            if (!utc.matches(raw)) return false
            val instant = try {
                SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss'Z'", Locale.US).apply {
                    isLenient = false
                    timeZone = TimeZone.getTimeZone("UTC")
                }.parse(raw)!!.time
            } catch (_: java.text.ParseException) { return false }
            val format = SimpleDateFormat("yyyy-M-d", Locale.US).apply { timeZone = beijing }
            val actual = format.format(instant)
            offsets[day]?.let { return actual == format.format(now + it * 86400000L) }
            val parts = digits.findAll(day).map { it.value.toInt() }.toList()
            return parts == actual.split("-").map(String::toInt).takeLast(parts.size)
        }

        // Inspect the whole current request. Never treat a line of quoted context as a new command.
        private fun deleteTargets(text: String, all: List<Entry>, now: Long): Set<String> {
            val request = text.trim().replace(Regex("[。！!]$"), "")
            if (breakLine.containsMatchIn(request)) return emptySet()
            val clauses = request.split(separators)
            val seen = mutableSetOf<String>()
            val deletes = mutableSetOf<String>()
            for ((i, raw) in clauses.withIndex()) {
                val clause = norm(raw)
                if (i > 0 && i == clauses.lastIndex && clause == "保留其他安排") continue
                val command = clause.replaceFirst(polite, "")
                val deletion = direct.matchEntire(command) ?: reversed.matchEntire(command)
                val action = deletion ?: move.matchEntire(command) ?: return emptySet()
                val target = all.singleOrNull { targetMatches(action.groupValues[1], it, now) }
                    ?: return emptySet()
                val uid = target["uid"] as? String ?: return emptySet()
                if (!seen.add(uid)) return emptySet()
                if (deletion != null) deletes.add(uid)
            }
            return deletes
        }

        private fun verifyDeletion(text: String, all: List<Entry>, before: Entry, change: JSONObject, now: Long) {
            require(listOf("title", "type", "start", "end").all { !change.has(it) || change.opt(it) == before[it] } &&
                listOf("loc", "remark", "priority", "completed", "reminder_minutes").none(change::has)) {
                "删除对象或字段不一致，请重新核对。"
            }
            val name = norm(before["title"] as String)
            if (name.isEmpty() || before["uid"] !in deleteTargets(text, all, now)) {
                throw DeleteNeedsReview("请在本轮明确写出删除指令和事项全名，清空地点或说明请单独操作。")
            }
            if (all.count { norm(it["title"] as? String ?: "") == name } != 1 ||
                all.count { it["uid"] == before["uid"] } != 1) {
                throw DeleteNeedsReview("存在同名或重复记录，请在日历核对后手动删除。")
            }
        }

        @JvmOverloads
        fun build(text: String, events: List<*>, matching: List<Entry>, first: Long,
                  endExclusive: Long, result: JSONObject, nowMillis: Long = System.currentTimeMillis(),
                  knownGroup: String? = null, conversational: Boolean = false): LocalPreview {
            val dates = AssistantDates()
            val intent = AllDayIntent(text)
            val status = NoticeStatus(text)
            var heldNotices = 0
            var heldDates = 0
            fun time(value: String) = dates.boundary(value, false)
            val changes = result.optJSONArray("changes") ?: JSONArray()
            require(changes.length() <= 40) { "日程预览过多，请分批处理" }
            batchGuidance(text, changes)?.let { return it }
            val all = events.filterIsInstance<Entry>()
            val additions = mutableListOf<String>()
            val taskAdditions = mutableListOf<String>()
            for (i in 0 until changes.length()) {
                val change = changes.getJSONObject(i)
                if (change.optString("action") != "add" || change.optBoolean("all_day")) continue
                when (change.optString("type")) {
                    "event" -> additions.add(change.optString("title"))
                    "task" -> taskAdditions.add(change.optString("title"))
                }
            }
            val target = NoticeTarget(text, all, nowMillis, knownGroup, additions, taskAdditions)
            val rows = mutableListOf<PreviewRow>()
            val used = mutableSetOf<String>()
            for (i in 0 until changes.length()) {
                val change = changes.getJSONObject(i)
                val action = change.optString("action")
                require(action in listOf("add", "move", "delete")) { "助手返回了不支持的日程操作" }
                val uid = if (action == "add") UUID.randomUUID().toString() else change.optString("uid")
                val before = if (action == "add") null else {
                    matching.singleOrNull { it["uid"] == uid }
                        ?: throw IllegalArgumentException("查询范围内找不到唯一原件，请重新预览")
                }
                require(uid.isNotBlank() && used.add(uid)) { "同一事项不能重复修改" }
                if (action == "delete") {
                    require(before?.get("all_day") != true) { "请在日历中核对全天事项" }
                    require(!change.has("all_day") || change.opt("all_day") == false) { "删除对象或字段不一致，请重新核对。" }
                    try {
                        verifyDeletion(text, all, requireNotNull(before), change, nowMillis)
                    } catch (error: DeleteNeedsReview) {
                        if (!conversational) throw error
                        return LocalPreview("找到相关日程，可以按时间和来源核对。", emptyList(), emptyList(),
                            needsCalendarReview = true)
                    }
                    rows.add(mapOf("id" to i, "kind" to action, "source" to text, "before" to before, "after" to null))
                    continue
                }
                fun field(key: String): String = if (change.has(key)) {
                    change.opt(key) as? String ?: throw IllegalArgumentException("字段必须是文本，清空请用空字符串")
                } else before?.get(key) as? String ?: ""
                val title = field("title").trim()
                val type = field("type")
                val start = field("start")
                val end = field("end")
                require(title.isNotEmpty() && title.length <= 200 && !title.contains(Regex("[\\n\\r]")) &&
                    type in listOf("event", "task")) { "日程标题或类型无效" }
                require(before == null || before["type"] == type) { "原日程类型不匹配" }
                require(change.has("start") == change.has("end")) { "请同时提供起止时间" }
                val wasAllDay = before?.get("all_day") == true
                val allDay = if (!change.has("all_day")) wasAllDay else change.opt("all_day") as? Boolean
                    ?: throw IllegalArgumentException("全天只适用于日程，请核对日期和类型")
                require(!allDay || type == "event") { "全天只适用于日程，请核对日期和类型" }
                require(before == null || wasAllDay == allDay || change.has("start")) { "请同时提供起止时间" }
                val a = dates.boundary(start, allDay)
                val b = dates.boundary(end, allDay)
                // A location-only edit to an ongoing event keeps its full dates.
                val unchanged = before != null && before["start"] == start && before["end"] == end
                require(if (unchanged) dates.overlaps(before, first, endExclusive)
                        else a in first until endExclusive && b <= endExclusive) { "请重新描述日期及查询范围" }
                require(if (type == "task") a == b else b - a >= 900000) { "日程结束时间无效" }
                val newDue = a.takeIf { action == "add" && type == "task" && change.opt("completed") != true }
                val source = if (action == "add") target.agendaSource(title, type == "task") else null
                if (status.hold(title, before?.get("title") as? String, newDue, source) ||
                    target.hold(before, title, a, b, allDay, !unchanged, type == "task",
                        change.opt("completed") == true)) {
                    heldNotices++
                    continue
                }
                if (!allDay && intent.requiresDate(title, before?.get("title") as? String)) {
                    require(changes.length() > 1) { "请确认全天日程的起止日期，不要以定时日程替代" }
                    heldDates++
                    continue
                }
                val after = mutableMapOf<String, Any?>(
                    "uid" to uid, "title" to title, "type" to type,
                    "start" to start, "end" to end, "all_day" to allDay,
                    "loc" to field("loc"), "remark" to field("remark"),
                    "priority" to (before?.get("priority") ?: 3),
                    "reminder_minutes" to if (before != null) before["reminder_minutes"] else if (allDay) null else if (type == "task") 60 else 15
                )
                if (change.has("priority")) {
                    val priority = change.opt("priority")
                    require(priority is Int && priority in 1..5) { "重要性应为 1 至 5 级" }
                    after["priority"] = priority
                }
                if (change.has("reminder_minutes")) {
                    val minutes = if (change.isNull("reminder_minutes")) null else change.opt("reminder_minutes")
                    require(minutes == null || (minutes is Int && minutes in 1..40320)) { "提醒时间无效" }
                    after["reminder_minutes"] = minutes
                }
                require(!change.has("completed") || (type == "task" && change.opt("completed") is Boolean)) {
                    "只有任务可以设置布尔完成状态"
                }
                if (type == "task") after["completed"] = change.opt("completed") ?: before?.get("completed") ?: false
                rows.add(mapOf("id" to i, "kind" to if (before == after) "same" else action,
                    "source" to (source ?: change.optString("source")), "before" to before, "after" to after))
            }
            // Partial selection must be safe in either proposal order. Keep the
            // original slots occupied too: a move or deletion may be unchecked.
            fun slot(item: Entry) = listOf(item["type"], item["title"], item["start"], item["end"])
            val occupied = all.mapTo(mutableSetOf(), ::slot)
            for (row in rows) {
                if (row["kind"] == "move") occupied.add(slot(row["after"] as Entry))
            }
            for ((index, row) in rows.withIndex()) {
                if (row["kind"] == "add" && !occupied.add(slot(row["after"] as Entry))) {
                    rows[index] = row + ("kind" to "same")
                }
            }
            // Never dereference the null after-image of a deletion.
            val replaced = rows.filter { it["kind"] != "same" }.mapNotNull { (it["before"] as? Entry)?.get("uid") }.toSet()
            val edits = rows.filter { it["kind"] != "same" }.mapNotNull { it["after"] as? Entry }
            val projected = edits + matching.filter { it["uid"] !in replaced }
            val conflicts = mutableListOf<PreviewRow>()
            for ((index, after) in edits.withIndex()) {
                if (after["type"] != "event" || after["all_day"] == true) continue
                for (other in projected.drop(index + 1)) {
                    if (other["type"] != "event" || other["all_day"] == true) continue
                    val start = maxOf(time(after["start"] as String), time(other["start"] as String))
                    val end = minOf(time(after["end"] as String), time(other["end"] as String))
                    if (end > start) conflicts.add(mapOf("titles" to listOf(after["title"], other["title"]),
                        "minutes" to (end - start) / 60000))
                }
            }
            val deletion = rows.any { it["kind"] == "delete" }
            val held = heldDates + heldNotices
            val editable = rows.any { it["kind"] != "same" }
            val summary = when {
                held > 0 -> buildString {
                    append(NoticeStatus.message(editable)).append('\n')
                    append("已暂缓 $held 项。")
                    if (heldNotices > 0) append("通知已撤回、时间未定或对象不明，请核对后重新指定。")
                    if (heldDates > 0) append("请核对全天日程的起止日期。")
                    if (deletion) append("删除仍需勾选并再次确认。")
                }
                deletion -> NoticeStatus.message(true) + "\n删除仍需勾选并再次确认，未确认前不会写入。"
                !editable && rows.isNotEmpty() -> NoticeStatus.message(false) + "\n与现有安排一致，无需再次写入。"
                else -> NoticeStatus.previewText(result.optString("notes"), editable, text)
                    .ifBlank { if (rows.isEmpty()) "没有需要变更的事项。" else "请核对下列候选。" }
            }
            return LocalPreview(summary, rows, conflicts)
        }
    }
}
