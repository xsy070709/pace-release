package com.pace.pace

import java.util.Calendar
import java.util.GregorianCalendar
import java.util.Locale
import java.util.TimeZone

/** Conservative check against the current user text, independent of model snippets.
 * Applies to add/move. Deletions still need the full existing authorization checks. */
internal class NoticeStatus(text: String) {
    private class Part(val text: String, var held: Boolean)
    private val parts = mutableListOf<Part>()
    private val withdrawn = mutableSetOf<String>()
    private val pendingNames = mutableSetOf<String>()
    private var unbound = false
    private var withdrawnThrough = 0

    init {
        var last: Part? = null
        // Do not split punctuation inside a literal title. An entire quoted
        // notice is still a notice, not an explicit title or field assignment.
        val clean = quoted.replace(text) { match -> split.replace(match.value, " ") }
        for (raw in clean.split(split)) {
            val word = compact(raw)
            if (word.isEmpty()) continue
            val body = word.substringBeforeField()
            if (body.isEmpty() || detail.matches(body)) continue
            if (last != null) {
                when (NoticeTarget.timeField(body, last.text)) {
                    NoticeTarget.Timing.PARSED -> continue
                    NoticeTarget.Timing.UNRESOLVED -> {
                        last.held = true
                        continue
                    }
                    NoticeTarget.Timing.OTHER -> Unit
                }
            }
            val command = if (literal.containsMatchIn(body)) quoted.replace(body, "") else body
            val previous = retract.containsMatchIn(command)
            val attached = status.matches(command)
            val uncertain = pending.containsMatchIn(command) || cancelled.containsMatchIn(command)
            if (previous || attached) {
                if (last == null) unbound = true else last.held = true
                // A retracted notice may span several instructions. A later
                // independent command still has to name its own target.
                if (previous && (command.contains("通知") || command.contains("消息"))) {
                    withdrawnThrough = parts.size
                }
                continue
            }
            val named = cancelAfter.matchEntire(command) ?: cancelBefore.matchEntire(command)
            if (named != null) {
                withdrawn.add(named.groupValues[1])
                continue
            }
            // "答辩的时间待定" can refer to "第2组答辩" even when another
            // instruction intervenes. Never resolve a short name by proximity.
            val subject = if (uncertain) namedStatus.matchEntire(
                decoration.replace(command, "")
            )?.groupValues?.get(1) else null
            if (subject != null) pendingNames.add(subject)
            val part = Part(body, uncertain)
            parts.add(part)
            last = part
        }
        for (i in 0 until withdrawnThrough) parts[i].held = true
    }

    private val restricted = unbound || withdrawn.isNotEmpty() || parts.any { it.held }

    fun hold(title: String, original: String?, newDue: Long?, agendaSource: String? = null): Boolean {
        if (!restricted) return false
        if (unbound) return true
        // In a mixed turn the original record must have a unique, affirmative
        // anchor. A model-supplied rename cannot move it into a safe clause.
        val name = compact(original ?: title)
        if (name.length < 2 || withdrawn.any { name.endsWith(it) || it.endsWith(name) }) return true
        // A shared shorthand holds all compatible candidates. A qualified
        // "第3组答辩" does not match a different group or an unrelated task.
        // A locally matched interval or deadline has its own source. Do not
        // count a separate 提交答辩材料 as a second occurrence of 答辩.
        val source = agendaSource?.let(::compact)
        val match = parts.singleOrNull {
            if (source != null) it.text == source else it.text.contains(name)
        } ?: return true
        if (match.held) return true
        val shared = pendingNames.filter { name.contains(it) || it.contains(name) }
        if (shared.isEmpty()) return false
        if (newDue == null || original != null) return true
        // "答辩时间待定" can hold every group move without also hiding
        // "另请在12月22日21:00前提交答辩PPT". Only a separate, fully timed
        // submission qualifies. Neither source text nor proposal order votes.
        return !submission(match, name, shared, newDue)
    }

    private fun submission(part: Part, name: String, shared: List<String>, due: Long): Boolean {
        val m = submit.matchEntire(part.text)?.groupValues ?: return false
        if (m[6].trim('「', '」', '“', '”', '"', '《', '》') != name) return false
        val clock = GregorianCalendar(TimeZone.getTimeZone("GMT+08:00"), Locale.US).apply {
            timeInMillis = due
        }
        if (m[1].isNotEmpty() && m[1].toInt() != clock[Calendar.YEAR] ||
            m[2].toInt() != clock[Calendar.MONTH] + 1 || m[3].toInt() != clock[Calendar.DAY_OF_MONTH] ||
            m[4].toInt() != clock[Calendar.HOUR_OF_DAY] || m[5].toInt() != clock[Calendar.MINUTE]) return false
        return shared.all { short ->
            name.length > short.length && name.startsWith(short) && parts.any {
                it !== part && it.text.contains(short) && reschedule.containsMatchIn(it.text.substringAfter(short))
            }
        }
    }

    private fun String.substringBeforeField(): String {
        val field = assignment.find(this) ?: return this
        if (getOrNull(field.range.first - 1) in listOf('（', '(')) return this
        return take(field.range.first)
    }

    companion object {
        private val spaces = Regex("""[\s\p{Z}\u200B\uFEFF]+""")
        private fun compact(value: String) = value.lowercase(Locale.ROOT).replace(spaces, "")
        private val split = Regex("""[，,。；;！!？?\r\n\u2028\u2029]+""")
        private val quoted = Regex("""「[^」]*」|“[^”]*”|"[^"]*"|《[^》]*》""")
        private val literal = Regex("""(?:新建|创建|添加|新增|标题|名称|任务|日程|活动)(?:任务|日程|活动)?[「“"《]""")
        private val assignment = Regex("""(?:备注|说明|地点|描述|地址)(?:改为|改成|写为|设为|设置为|填为|[为是:：])""")
        private val detail = Regex("""(?:地点|会场|教室|地址|联系人|负责人).+""")
        private val pending = Regex(
            """暂定|待定|待确认|还没定|拟改|另行通知|时间未定|暂不安排|先别安排|暂缓|""" +
            """不确定|未确定|未确认|不改到|不调到|不改至|不调整到|仍按原(?:定|计划)"""
        )
        private val retract = Regex(
            """(?:忽略|撤销|撤回|作废|取消)(?:刚才(?:那[条次个])?|上(?:一)?[条则个]|前一条)(?:的)?(?:通知|改期|调整|消息|安排)?""" +
            """|(?:刚才(?:那[条次个])?|上(?:一)?[条则个]|前一条)(?:的)?(?:通知|改期|调整|消息|安排)?(?:已)?(?:撤销|取消|作废|撤回)"""
        )
        private val cancelAfter = Regex("""(?:请)?(.{2,40}?)(?:的)?(?:改期|调整)(?:已经|已)?(?:撤销|取消|作废|撤回)""")
        private val cancelBefore = Regex("""(?:请)?(?:撤销|取消|作废|撤回)(.{2,40}?)(?:的)?(?:改期|调整)""")
        private val cancelled = Regex("""(?:改期|调整|通知|安排|任务|会议|活动)(?:已)?(?:撤销|取消|作废|撤回)(?!提醒|完成)""")
        private val status = Regex(
            """(?:(?:这|本|该)(?:一)?(?:项|条|次)?(?:任务|安排|活动|通知|会议|改期|调整)?|此项)?""" +
            """(?:但|不过)?(?:具体|最终|确切)?(?:截止|开始|结束|交付|提交)?(?:时间|时刻|日期|安排|改期|调整)?""" +
            """(?:仍然|仍|目前|已经|已|暂时|暂|尚|还|将|请|先|为|：|:)?""" +
            """(?:暂停|未定|没定|取消|撤销|撤回|作废|不确定|未确定|未确认|待定|待确认|另行通知|以另行通知为准|先别安排|暂缓|暂不安排|暂定(?:为.+)?)""" +
            """(?:(?:这|该|本)一?(?:项|条|次)(?:任务|安排|活动|通知|改期)?)?"""
        )

        private val reschedule = Regex("""^(?:(?:由|从|原定).{0,48}?)?(?:改至|改到|调整至|调整到|移至|移到|改为)""")
        private val submit = Regex(
            """(?:另(?:外)?)?(?:各组|大家|各位)?(?:请)?(?:务必)?[在于](?:([0-9]{4})年)?""" +
            """([0-9]{1,2})月([0-9]{1,2})日([0-9]{1,2})[:：]([0-9]{2})前?(?:提交|上交|交)(.+)"""
        )
        private val decoration = Regex("""[「」“”"《》（）()]""")
        private val namedStatus = Regex("""(?:关于)?(.{2,96}?)的?(?:${status.pattern})""")

        private const val write = """(?:新增|新建|添加|创建|删除|改期|改到|改至|移至|写入|修改|更新|保存|移除|安排好|同步)"""
        private val readRequest = Regex("""^(?:请)?(?:帮我)?(?:查|看看|列出|请问|有哪些)""")
        private val command = Regex(
            """(?:改|调|调整|挪|移|延|顺延|推迟|提前|更改|变更|定)(?:到|至|为|成|在)|""" +
            """(?:并|然后|再|帮我|请)(?:把|将|记|安排|改期|新增|创建|删除|保存|修改|更新)"""
        )
        private val requested = Regex(
            write + "|" + command.pattern + """|(?:^|[天日号点时分0-9])安排(?=[^,?。!？])|记到日历|设置提醒|删掉|清空(?:地点|备注|说明)"""
        )
        private val writes = Regex(
            """已(?:经)?(?:[帮为替][你您])?(?:成功|完成)?(?:[把将][^。!?！？,，;；]{1,200}?)?""" +
            """$write(?!的(?:日程|任务|事项|安排|提醒|记录))|(?<![没未不])$write(?:成功|完毕|好了|完成|到了|了(?!吗))|搞定|办妥"""
        )
        // Keep bounded, non-receipt explanations. Neither a question mark
        // nor a model response field can decide whether a write happened.
        private val explanation = Regex(
            """(?:请(?:问|核对|确认|说明|提供|补充|选择)[^,。!?;]{0,80}|""" +
            """[^,。!?;]{0,60}(?:几点|哪天|哪一[天项场个]|什么时候|是什么|多久|是否正确)[呢吗]?|""" +
            """[^,。!?;]{0,60}(?:冲突|重叠)(?:,请(?:核对|确认))?|""" +
            """(?:没有|未找到|找不到|无|缺少|当[日天]没有)[^,。!?;]{1,60}|""" +
            """(?:查询到|查到|我查到了|看看|以下是|我已(?:经)?(?:把|将))?[^,。!?;]{0,30}""" +
            """(?:已(?:保存|创建)的(?:日程|任务|事项|安排|提醒|记录)|列在下方)(?:列出来了)?)[。!?]?"""
        )
        private val affirmative = Regex("""已(?!保存的|创建的)|成功|完毕|好了|搞定|办妥|完成了""")
        private val listed = Regex("""^我已(?:经)?[把将](?=.*列)""")
        private val sentence = Regex("""(?<=[。!?！？；;])|[\r\n]+""")

        private fun safeText(text: String) = text.split(sentence).filter { line ->
            val words = compact(line).replace('，', ',').replace('？', '?').replace('！', '!')
            explanation.matches(words) && !writes.containsMatchIn(words) &&
                !affirmative.containsMatchIn(listed.replaceFirst(words, ""))
        }.joinToString("") { it.trim() }

        fun message(editable: Boolean) = if (editable) "本轮仅供预览，未写入日历。" else "本轮未写入日历。"

        @JvmOverloads
        fun previewText(text: String, candidates: Boolean = false, request: String = ""): String {
            val explicit = request.split(split).any {
                val prompt = compact(it)
                requested.containsMatchIn(prompt) &&
                    (!readRequest.containsMatchIn(prompt) || command.containsMatchIn(prompt))
            }
            if (!explicit && !candidates && !writes.containsMatchIn(compact(text))) return text
            val safe = safeText(text)
            val detail = when {
                safe.isNotEmpty() -> "助手说明：$safe"
                candidates -> "请逐项核对后确认。"
                else -> "请核对日历或补充具体要求。"
            }
            return message(candidates) + "\n" + detail
        }
    }
}
