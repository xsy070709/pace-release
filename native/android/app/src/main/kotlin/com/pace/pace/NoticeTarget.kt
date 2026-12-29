package com.pace.pace

import java.util.Calendar
import java.util.GregorianCalendar
import java.util.Locale
import java.util.TimeZone

/**
 * Reject a plausible-looking model target when the actual notice or the full
 * local collection contradicts it. Never infer identity from model excerpts.
 */
internal class NoticeTarget(
    text: String, private val all: List<Map<*, *>>, private val now: Long,
    knownGroup: String? = null, additions: List<String> = emptyList(), tasks: List<String> = emptyList()
) {
    private val dates = AssistantDates()
    // Only standalone time fields continue the preceding item. A note, another
    // subject or a reminder is never evidence of this event's duration.
    private val originals = text.split(split).map(String::trim).filter(String::isNotBlank)
    private val rawParts = originals.map(::compact)
    private val question = '?' in text || '？' in text
    private val agenda = agendaRows(rawParts, additions.map(::compact), question)
    private val taskRows = if (agenda != null && !question && tasks.isNotEmpty())
        agendaTaskRows(tasks) else emptyMap()

    // A task is not evidence for an event. Bind only a separate submission
    // deadline, with or without its verb, and never pick between namesakes.
    private fun agendaTaskRows(proposed: List<String>): Map<String, Int> {
        val rows = mutableMapOf<String, Int?>()
        for ((index, row) in rawParts.withIndex()) {
            if (agendaRow.matches(row) || row == "两场二选一" ||
                index > 0 && row in attachedStatus && agendaRow.matches(rawParts[index - 1])) continue
            val fields = agendaDeadline(row) ?: return emptyMap()
            val label = fields.last()
            val verb = fields[fields.lastIndex - 1]
            for (name in listOf(label, verb + label)) {
                rows[name] = if (name in rows) null else index
            }
        }
        // One source must not produce both 报告 and 提交报告.
        val counts = proposed.mapNotNull { rows[compact(it)] }.groupingBy { it }.eachCount()
        return rows.mapNotNull { (name, i) ->
            if (i != null && counts[i] == 1) name to i else null
        }.toMap()
    }

    fun agendaSource(title: String, task: Boolean): String? {
        if (agenda == null) return null
        val index = if (task) taskRows[compact(title)] else agenda[compact(title)]
        return index?.let { originals[it] }
    }
    private val eventParts = buildList {
        val buffer = StringBuilder()
        var owner = ""
        for (raw in rawParts) {
            val part = eventPart(raw)
            if (part.isEmpty()) continue
            if (buffer.isNotEmpty() && timeField(part, owner) != Timing.PARSED &&
                !clockContinuation(part, owner, buffer.length > owner.length)) {
                add(buffer.toString())
                buffer.clear()
            }
            if (buffer.isNotEmpty()) buffer.append('。') else owner = part
            buffer.append(part)
        }
        if (buffer.isNotEmpty()) add(buffer.toString())
    }
    private val declared = rawParts.flatMap { part ->
        identity.findAll(part).map { normalize(it.groupValues[1]) }
    }.toSet()
    private val own = declared.singleOrNull() ?: knownGroup?.let(::compact)
        ?.takeIf { team.matches(it) }?.let(::normalize)

    private fun clock(ms: Long) = GregorianCalendar(beijing, Locale.US).apply { timeInMillis = ms }
    private fun Calendar.minuteOfDay() = get(Calendar.HOUR_OF_DAY) * 60 + get(Calendar.MINUTE)
    private fun minutes(period: String, hour: String, minute: String): Int? {
        val value = hour.toInt()
        val rest = minute.toInt()
        if (value > 23 || rest > 59) return null
        val adjusted = when (period) {
            "下午", "晚上" -> if (value in 1..11) value + 12 else value
            "凌晨" -> if (value == 12) 0 else value
            else -> value
        }
        return adjusted * 60 + rest
    }

    private fun matches(value: MatchResult, ms: Long, allDay: Boolean, inferYear: Boolean = false): Boolean {
        val fields = value.groupValues
        val target = clock(ms)
        if (fields[1].isNotEmpty()) {
            val delta = offsets[fields[1]] ?: return false
            val expected = clock(now + delta * 86_400_000L)
            if (target[Calendar.YEAR] != expected[Calendar.YEAR] ||
                target[Calendar.DAY_OF_YEAR] != expected[Calendar.DAY_OF_YEAR]) return false
        } else if (fields[2].isNotEmpty() && fields[2].toInt() != target[Calendar.YEAR] ||
            fields[3].isNotEmpty() && fields[3].toInt() != target[Calendar.MONTH] + 1 ||
            fields[4].toInt() != target[Calendar.DAY_OF_MONTH]) return false
        if (inferYear && fields[2].isEmpty() && fields[3].isNotEmpty()) {
            val reference = clock(now)
            val diff = reference[Calendar.MONTH] - target[Calendar.MONTH]
            val year = when {
                diff >= 6 -> reference[Calendar.YEAR] + 1
                diff < 0 || diff == 0 && target[Calendar.DAY_OF_MONTH] >= reference[Calendar.DAY_OF_MONTH] ->
                    reference[Calendar.YEAR]
                else -> return false
            }
            if (target[Calendar.YEAR] != year) return false
        }
        if (fields[6].isEmpty()) return true
        return !allDay && minutes(fields[5], fields[6], fields[7]) == target.minuteOfDay()
    }

    private fun matchesOriginal(value: MatchResult, entry: Map<*, *>): Boolean {
        val day = entry["all_day"] == true
        val raw = entry["start"] as? String ?: return false
        val end = entry["end"] as? String ?: return false
        return try {
            if (!matches(value, dates.boundary(raw, day), day)) return false
            val fields = value.groupValues
            if (fields[8].isEmpty()) return true
            val finish = clock(dates.boundary(end, day))
            !day && fields[8].toInt() == finish[Calendar.HOUR_OF_DAY] &&
                fields[9].toInt() == finish[Calendar.MINUTE]
        } catch (_: IllegalArgumentException) { false }
    }

    // A stated finish date is a constraint on the end, not an alternative
    // start. Compare dates in Beijing even on devices in other time zones.
    private fun endOffset(marker: String, start: Long): Int? {
        if (marker == "次日" || marker == "翌日") return 1
        fun day(ms: Long) = (ms + beijing.rawOffset) / 86_400_000L
        offsets[marker]?.let { return (day(now) - day(start)).toInt() + it }
        val (year, month, date) = calendarDay.matchEntire(marker)?.destructured ?: return null
        val last = clock(start)
        val rollover = last[Calendar.MONTH] + 1 - month.toInt() >= 6
        val y = year.toIntOrNull() ?: (last[Calendar.YEAR] + if (rollover) 1 else 0)
        last.isLenient = false
        last.set(y, month.toInt() - 1, date.toInt())
        return try { (day(last.timeInMillis) - day(start)).toInt() }
        catch (_: IllegalArgumentException) { null }
    }

    // A matching start alone cannot authorize a longer or shorter event.
    // Compare the elapsed minutes too, so tomorrow's 19:30 is not today's.
    private fun matchesInterval(raw: String, start: Long, end: Long): Boolean {
        val text = hourRange.replace(raw) {
            val (first, separator, last) = it.destructured
            "$first:00$separator$last:00"
        }
        val spans = interval.findAll(text).take(2).toList()
        val rest = interval.replace(text, " ")
        val endings = finish.findAll(rest).take(2).toList()
        val lengths = lengthField.findAll(rest).take(2).toList()
        // After removing the known endpoints only one start may remain.
        val remaining = finish.replace(rest, " ")
        val unbound = explicitClock.findAll(remaining).take(2).count()
        if (spans.size + unbound > 1) return false
        if (spans.isEmpty() && endings.isEmpty() && lengths.isEmpty()) return true
        if (spans.size > 1 || endings.size > 1 || lengths.size > 1) return false
        val clocks = wall.findAll(remaining).take(2).toList()
        if (spans.size + clocks.size != 1) return false
        val (period, h, m) = (spans.singleOrNull() ?: clocks.single()).destructured
        val from = minutes(period, h, m) ?: return false
        if (clock(start).minuteOfDay() != from || end <= start) return false
        fun matchesEnd(marker: String, label: String, eh: String, em: String): Boolean {
            val inherit = marker.isEmpty() && period in listOf("下午", "晚上") && eh.toInt() >= h.toInt()
            val to = minutes(if (label.isEmpty() && inherit) period else label, eh, em) ?: return false
            val days = when {
                marker.isNotEmpty() -> endOffset(marker, start) ?: return false
                to < from -> 1
                else -> 0
            }
            return end - start == (to - from + days * 1440L) * 60_000L
        }
        for (span in spans) {
            val (_, _, _, tomorrow, label, eh, em) = span.destructured
            if (!matchesEnd(tomorrow, label, eh, em)) return false
        }
        for (ending in endings) {
            val field = ending.value
            val (label, eh, em) = wall.find(field)?.destructured ?: return false
            if (!matchesEnd(endDay.find(field)?.value.orEmpty(), label, eh, em)) return false
        }
        for (length in lengths) {
            val (hours, extra, count) = length.destructured
            val base = if (hours == "半") 30 else (hours.toIntOrNull() ?: 0) * 60
            val duration = base + (extra.toIntOrNull() ?: count.toIntOrNull() ?: 0)
            if (end - start != duration * 60_000L) return false
        }
        return true
    }

    fun hold(original: Map<*, *>?, title: String, target: Long, end: Long, allDay: Boolean,
             timeChanged: Boolean, task: Boolean, completed: Boolean): Boolean {
        val parts = if (task || allDay) rawParts else eventParts
        val name = compact((original?.get("title") as? String) ?: title)
        val group = team.find(name)?.value?.let(::normalize)
        val base = team.replace(name, "").trimStart('的')
        val clauses = if (original == null && agenda != null) {
            if (allDay || task && completed) return true
            val index = if (task) taskRows[name] else agenda[name]
            listOf(rawParts[index ?: return true])
        } else parts.filter { it.contains(name) }
        val relevant = if (group != null) parts.filter { part ->
            (base.isNotBlank() && part.contains(base) || part.contains(name)) &&
                (move.containsMatchIn(part) || due.containsMatchIn(part))
        } else clauses
        val candidates = all.filter {
            it["type"] == (if (task) "task" else "event") &&
                compact(it["title"] as? String ?: "") == name
        }
        if (original == null && task && clauses.any { it.contains("仍") || it.contains("不变") } &&
            candidates.isNotEmpty() && candidates.none {
                runCatching { dates.boundary(it["start"] as String, false) == target }.getOrDefault(false)
            }) return true
        if (original != null && (all.count { it["uid"] == original["uid"] } != 1 ||
            candidates.none { it == original })) return true

        val affected = relevant.ifEmpty {
            // An unrelated reminder preference is not a team assignment.
            if (original == null) parts.filter { due.containsMatchIn(it) &&
                (it.contains(name) || it.contains("提交") && it.substringAfterLast("提交").let { label ->
                    label.isNotEmpty() && name.contains(label)
                }) }
            else parts.filter { move.containsMatchIn(it) }
        }
        val dated = affected.filter { move.containsMatchIn(it) || due.containsMatchIn(it) }
            .ifEmpty { affected }.distinct()
        // A group-qualified original must not be changed by a clause for a
        // different team, or by an unqualified shorthand shared across teams.
        val subjects = dated.flatMap { groupsIn(it) }.toSet()
        if ((subjects.isNotEmpty() || group != null) && declared.size > 1) return true
        if (group != null && (own != null && group != own ||
            subjects.isNotEmpty() && group !in subjects)) return true
        if (group != null && subjects.isEmpty() && own == null && base.isNotBlank() &&
            all.any { it["type"] == original?.get("type") && it["uid"] != original?.get("uid") &&
                team.replace(compact(it["title"] as? String ?: ""), "").trimStart('的') == base }) return true
        val selected = group ?: own
        val eligible = dated.filter { part ->
            val groups = groupsIn(part)
            groups.isEmpty() || groups.size == 1 && selected in groups
        }
        if (subjects.isNotEmpty() && eligible.isEmpty() && (timeChanged || group != null)) return true
        if (original != null && eligible.isEmpty() && candidates.size > 1) return true
        val movements = eligible.filter { move.containsMatchIn(it) }
        // Returning the original times with a new location must not bypass
        // an explicit reschedule. Leave ordinary location-only edits alone.
        val checkTime = timeChanged || !task && !allDay && movements.any { clause ->
            val destination = clause.substringAfter(move.find(clause)?.value ?: return@any false)
            interval.containsMatchIn(destination) || finish.containsMatchIn(destination) ||
                lengthField.containsMatchIn(destination) || explicitClock.findAll(destination).take(2).count() > 1
        }
        if (!checkTime && candidates.size <= 1) return false
        if (original != null) {
            if (movements.size > 1) return true
            val clause = movements.singleOrNull() ?: eligible.singleOrNull()
            // Only the portion preceding the move verb can identify the
            // original. The destination must never break a same-title tie.
            val verb = clause?.let { move.find(it) }
            val from = if (verb != null) point.findAll(clause.substring(0, verb.range.first)).toList() else emptyList()
            if (from.size > 1) return true
            val source = from.singleOrNull()
            if (source != null && !matchesOriginal(source, original)) return true
            if (candidates.size > 1 && (source == null ||
                candidates.count { matchesOriginal(source, it) } != 1)) return true
            if (timeChanged && candidates.any { it["uid"] != original["uid"] &&
                    it["start"] is String && runCatching {
                        dates.boundary(it["start"] as String, it["all_day"] == true) == target
                    }.getOrDefault(false) }) return true
        }
        if (!checkTime) return false
        val instructions = if (original != null && movements.isNotEmpty()) movements else eligible
        for (clause in instructions) {
            val verb = move.find(clause)
            val destination = if (original != null && verb != null) clause.substring(verb.range.last + 1) else clause
            if (vague.containsMatchIn(destination) && !time.containsMatchIn(destination)) return true
            if (!task && !allDay && !matchesInterval(destination, target, end)) return true
            val startText = if (task || allDay) destination else finish.replace(destination, " ")
            val date = point.find(startText) ?: continue
            // E.g. "明天下班前" cannot be converted into a 17:00 clock by guessing.
            if (task && date.groupValues[1].isNotEmpty() && date.groupValues[6].isEmpty() &&
                !time.containsMatchIn(destination)) return true
            if (!matches(date, target, allDay, inferYear = original == null && agenda != null)) return true
        }
        return false
    }

    enum class Timing { PARSED, UNRESOLVED, OTHER }

    companion object {
        private val beijing = TimeZone.getTimeZone("GMT+08:00")
        private val spaces = Regex("""[\s\p{Z}]+""")
        private fun compact(value: String) = value.lowercase(Locale.ROOT).replace(spaces, "").replace('：', ':')
        private val split = Regex("""[。！？；，,;!\n\r]+""")
        private const val teamName = """(?:第?[0-9一二三四五六七八九十两]+[组队]|[甲乙丙丁戊己庚辛壬癸][组队])"""
        private val team = Regex(teamName)
        // "19:30组会" is a meeting at 19:30, not a reference to team 30.
        private val clockBeforeMeeting = Regex("""(?<!\d)(?:[01]?[0-9]|2[0-3]):[0-5][0-9](?=组会)""")
        private fun groupsIn(part: String) = team.findAll(clockBeforeMeeting.replace(part, ":"))
            .map { normalize(it.value) }.toSet()
        private val identity = Regex("""我(?:是|在|属于|所在的是)($teamName)""")
        private fun normalize(value: String): String {
            val label = value.removePrefix("第")
            val digit = "〇一二三四五六七八九十".indexOf(label.first())
            return if (label.length == 2 && digit > 0) "$digit${label.last()}" else label
        }
        private val move = Regex("""(?:改|调|调整|移|推迟|提前|更改|变更)(?:到|至|为)""")
        private val due = Regex("""提交|上交|截止|交付|前发|前交|前完成""")
        private val offsets = mapOf("昨天" to -1,"今天" to 0,"明天" to 1,"后天" to 2,"大后天" to 3)
        private val time = Regex("""[0-9]{1,2}:[0-9]{2}""")
        private const val wallTime = """(凌晨|上午|下午|晚上|中午)?([0-9]{1,2}):([0-9]{2})"""
        private val wall = Regex(wallTime)
        private val hourRange = Regex("""(?<!\d)([0-9]{1,2})[点时]([-–—~～至到])([0-9]{1,2})[点时](?![\d半一三])""")
        private val interval = Regex("""(?<![\d:])$wallTime[-–—~～至到](次日|翌日)?$wallTime(?!\d)""")
        private val calendarDay = Regex("""(?:(\d{4})年)?(\d{1,2})月(\d{1,2})[日号]""")
        private val agendaRow = Regex(calendarDay.pattern + interval.pattern + "([a-z一-龥]{2,40})")
        private val agendaTask = Regex(
            "(?:另(?:外)?)?请?(?:务必)?[在于]?" + calendarDay.pattern + wallTime +
                "前?(提交|上交|交付|上传|交(?!付))([a-z一-龥]{2,40})"
        )
        private fun agendaDeadline(row: String) = agendaTask.matchEntire(row)?.groupValues
            ?.takeUnless { rowQualifier.containsMatchIn(it.last()) }
        private val attachedStatus = setOf("时间待定", "暂定", "撤回上一条", "取消上一条")
        // A copied choice or instruction is not an independent title. 设备调试 is.
        private val rowQualifier = Regex(
            "[a-z][组队]|[另暂或撤未不仅只拟若吗]|待[定确]|[备候]选|候补|选择|[选择]一|其一|可能|如果|是否|无[需须]|" +
                "取消|作废|废止|改[期天]|调整|更正|推迟|延期|延后|" +
                "结束|散会|收尾|离场|为止|截止|持续|提醒|备注|说明|通知|时间|日期"
        )

        // Null means ordinary text. An empty map holds ambiguous lists, including extra instructions.
        private fun agendaRows(parts: List<String>, names: List<String>, question: Boolean): Map<String, Int>? {
            val labels = parts.map { agendaRow.matchEntire(it.trimEnd('?'))?.groupValues?.last() }
            if (labels.count { it != null } < 2) return null
            if (question) return emptyMap()
            val rows = mutableMapOf<String, Int>()
            val optional = mutableSetOf<String>()
            for ((i, row) in parts.withIndex()) {
                val label = labels[i]
                if (label == null) {
                    // The model may omit this held row. NoticeStatus still
                    // rejects it if it is included in the proposal.
                    val previous = labels.getOrNull(i - 1)
                    if (previous != null && row in attachedStatus) {
                        optional.add(previous)
                        continue
                    }
                    if (agendaDeadline(row) != null) continue
                    return emptyMap()
                }
                if (rowQualifier.containsMatchIn(label) ||
                    team.containsMatchIn(label) || move.containsMatchIn(label) ||
                    rows.keys.any { it in label || label in it }) return emptyMap()
                rows[label] = i
            }
            val proposed = names.toSet()
            if (proposed.size != names.size || !rows.keys.containsAll(proposed) ||
                !proposed.containsAll(rows.keys - optional)) return emptyMap()
            return rows
        }

        private val endDay = Regex("""(?:次日|翌日|大后天|后天|明天|今天|昨天|""" + calendarDay.pattern + ")")
        private val endPoint = endDay.pattern + "?" + wallTime
        private const val finishLabel = """结束(?:时间|时刻)?[为是在于:]?"""
        private val finish = Regex(
            "(?:" + endDay.pattern + finishLabel + wallTime + "|" + finishLabel + endPoint +
                "|" + endPoint + "(?:准时|正式)?(?:结束|散会)|(?:到|至)" + endPoint + "为止)"
        )
        private const val number = """[0-9一二三四五六七八九十两零〇]{1,4}"""
        private const val clockToken = """$number(?::[0-9]{2}|[点时](?:半|${number}分?)?)"""
        private val explicitClock = Regex("""(?<![0-9])$clockToken(?![0-9])""")
        private const val dayToken = """(?:(?:${number}年)?(?:${number}月)?$number[日号]|大后天|[今明后昨][天日]|今晚|明早|明晚|次日|翌日|(?:本|这|下|上)?(?:周|星期|礼拜)[一二三四五六日天1-7])"""
        private const val period = """(?:凌晨|早上|上午|中午|下午|晚上|下班|上课|放学)"""
        private val reminderClock = Regex(
            """(?:并|请|记得)?(?:在|于)?$dayToken?$period?$clockToken(?:提醒|喊|叫|通知)我?(?:一下)?$""" +
            """|(?:并|请)?提醒(?:我)?(?:时间)?[为是:]?(?:在|于)?$dayToken?$period?$clockToken$"""
        )
        private val inlineDetail = Regex("""(?:备注|说明|地点|地址)(?:改为|改成|为|是|:)""")
        private val newAction = Regex(
            """提交|上交|交付|上传|前交|前发|前完成|提醒我|新建|创建|新增|添加|另约|另行安排"""
        )
        private val timeSubject = Regex(
            """^(?:开始|结束|起止|具体|最终)?(?:时间|时刻|日期)|^(?:预计|预定|拟|将|计划|安排在|最[迟晚早])"""
        )
        private val beforeClock = Regex(
            """(?:$dayToken|$period|预计|最晚|最迟|最早|直到|不超过|不得晚于|延续|""" +
            """截止|截至|约莫|大约|大概|将于|请于|不晚于|在|于|到|至|约|才|前|后|:){1,8}$"""
        )
        private val otherStart = Regex("""[^0-9:]{2,}(?:开始|开场|开幕)|(?:另有|另开|参加|开始|安排|开|有).{2,}""")

        private fun eventPart(raw: String): String {
            if (detail.matches(raw)) return ""
            val part = inlineDetail.find(raw)?.let { raw.take(it.range.first) } ?: raw
            val index = reminderClock.find(part)?.range?.first ?: return part
            val before = part.take(index)
            return if (index == 0 || explicitClock.containsMatchIn(before)) before else part
        }

        // Keep an unbound clock on the same subject even if the closing verb
        // is unknown. Explicit submissions, reminders and new names stand alone.
        private fun clockContinuation(part: String, owner: String, hasFields: Boolean): Boolean {
            val clock = explicitClock.find(part) ?: return false
            if ("通知" in owner && calendarDay.containsMatchIn(owner) && !move.containsMatchIn(owner)) return false
            if (newAction.containsMatchIn(part) ||
                !(hasFields || explicitClock.containsMatchIn(owner) || move.containsMatchIn(owner))) return false
            val prefix = part.take(clock.range.first)
            if (timeSubject.containsMatchIn(prefix)) return true
            if (move.containsMatchIn(prefix)) return false
            val name = beforeClock.replace(prefix, "").removeSuffix("的")
            if (name.isNotEmpty()) return name in owner || prefix.endsWith("到") || prefix.endsWith("至")
            return !otherStart.matches(part.substring(clock.range.last + 1))
        }
        private val lengthField = Regex(
            """(?:持续|历时|时长|共)(?:为|是|:)?(?:(半|[0-9]{1,3})个?小时(?:([0-9]{1,2})分钟)?|([0-9]{1,5})分钟)"""
        )
        private val timePart = Regex(listOf("$wallTime(?:开始)?", finish.pattern, lengthField.pattern, interval.pattern)
            .joinToString("|"))
        private val detail = Regex("""(?:地点|地址|联系人|负责人|会场|教室|备注|说明[:：为是]).+|(?:请|并|记得|要)?提前.{1,16}(?:提醒|喊|叫|通知)我?""")
        private val suffix = Regex("(?:" + finish.pattern + "|" + lengthField.pattern + ")$")
        private val timeHint = Regex(
            """结束(?:时间|时刻|[为是在于:]|(?=\d))|持续|历时|时长|""" +
            """(?:预计|将于|请于|在|于)?[0-9一二三四五六七八九十两年月日号点时分半刻昨今天明后次翌凌晨早上下午晚中:：/\-]{1,40}结束"""
        )

        fun timeField(part: String, owner: String): Timing {
            val value = part.replace('：', ':')
            if (timePart.matches(value)) return Timing.PARSED
            fun belongs(pattern: Regex): Boolean {
                val field = pattern.find(value) ?: return false
                val name = value.take(field.range.first).removeSuffix("的")
                return field.range.first == 0 || name.isNotEmpty() && name in owner
            }
            return when {
                belongs(suffix) -> Timing.PARSED
                belongs(timeHint) -> Timing.UNRESOLVED
                else -> Timing.OTHER
            }
        }
        private val vague = Regex("""下班前|下班时|放学前|收工前""")
        private val point = Regex(
            """(?:(大后天|昨天|今天|明天|后天)|(?:(\d{4})年)?(?:(\d{1,2})月)?(\d{1,2})[日号])""" +
            """(?:(上午|下午|晚上|凌晨|中午)?(\d{1,2}):(\d{2})(?:[–—~-](\d{1,2}):(\d{2}))?)?"""
        )
    }
}
