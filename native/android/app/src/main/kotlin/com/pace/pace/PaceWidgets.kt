package com.pace.pace

import android.app.AlarmManager
import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.os.Build
import android.content.res.Configuration
import android.graphics.Color
import android.util.SizeF
import android.util.TypedValue
import android.view.View
import android.util.AtomicFile
import android.widget.RemoteViews
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.FileNotFoundException
import java.io.IOException
import java.util.Calendar
import java.util.Locale
import java.util.TimeZone
import java.util.UUID

class AgendaWidget : PaceWidgetProvider("agenda")
class AgendaGridWidget : PaceWidgetProvider("agenda-grid")
class TaskWidget : PaceWidgetProvider("tasks")
class DeadlineWidget : PaceWidgetProvider("deadlines")
class CountdownWidget : PaceWidgetProvider("countdowns")

abstract class PaceWidgetProvider(private val kind: String) : AppWidgetProvider() {
    override fun onUpdate(context: Context, manager: AppWidgetManager, ids: IntArray) {
        val snapshot = PaceWidgets.read(context)
        ids.forEach { PaceWidgets.render(context, manager, it, kind, snapshot) }
        PaceWidgets.scheduleMidnight(context)
    }

    override fun onAppWidgetOptionsChanged(
        context: Context, manager: AppWidgetManager, id: Int, options: Bundle,
    ) = PaceWidgets.render(context, manager, id, kind, PaceWidgets.read(context))

    override fun onDisabled(context: Context) {
        PaceWidgets.scheduleMidnight(context)
    }

    override fun onReceive(context: Context, intent: Intent) {
        super.onReceive(context, intent)
        when (intent.action) {
            PaceWidgets.MIDNIGHT, Intent.ACTION_BOOT_COMPLETED, Intent.ACTION_TIME_CHANGED,
            Intent.ACTION_TIMEZONE_CHANGED, Intent.ACTION_MY_PACKAGE_REPLACED ->
                PaceWidgets.refresh(context)
        }
    }
}

internal object PaceWidgets {
    const val MIDNIGHT = "com.pace.pace.widget.MIDNIGHT"
    private const val OPEN = "com.pace.pace.widget.OPEN"
    private const val LINK = "com.pace.pace.widget.LINK"
    private const val MINUTES = 1440L
    private const val MILLIS_PER_DAY = 86400000L
    private const val PACE_EPOCH_DAY = 20787L
    private val providers = mapOf(
        "agenda" to AgendaWidget::class.java,
        "agenda-grid" to AgendaGridWidget::class.java,
        "tasks" to TaskWidget::class.java,
        "deadlines" to DeadlineWidget::class.java,
        "countdowns" to CountdownWidget::class.java,
    )
    private val titles = mapOf(
        "agenda" to "今日日程",
        "agenda-grid" to "日程视图",
        "tasks" to "待办清单",
        "deadlines" to "截止日期",
        "countdowns" to "倒数日",
    )
    private var canReadCache = true
    private fun cache(context: Context) = AtomicFile(File(context.noBackupFilesDir, "widgets-v1.json"))
    private fun visibility(context: Context) =
        context.getSharedPreferences("widget-visibility", Context.MODE_PRIVATE)

    private fun nonce(context: Context): String {
        val prefs = context.getSharedPreferences("widget-links", Context.MODE_PRIVATE)
        return prefs.getString("nonce", null) ?: UUID.randomUUID().toString().also {
            prefs.edit().putString("nonce", it).commit()
        }
    }

    private fun readFile(context: Context): JSONObject? = try {
        JSONObject(cache(context).readFully().toString(Charsets.UTF_8)).takeIf {
            it.optInt("version") == 1 && it.optString("scope").isNotBlank()
        }
    } catch (_: FileNotFoundException) {
        null
    } catch (_: Exception) {
        null
    }

    fun read(context: Context): JSONObject? {
        if (!canReadCache) return null
        val scope = visibility(context).getString("scope", null) ?: return null
        return readFile(context)?.takeIf { it.optString("scope") == scope }
    }

    private fun clear(context: Context): Boolean {
        canReadCache = false
        val visibilityCleared = visibility(context).edit().remove("scope").commit()
        cache(context).delete()
        refresh(context)
        return visibilityCleared || readFile(context) == null
    }

    private fun publish(context: Context, payload: Map<*, *>): Boolean {
        val scope = payload["scope"] as? String ?: return false
        val file = cache(context)
        try {
            val data = JSONObject(payload).toString().toByteArray(Charsets.UTF_8)
            if (data.size > 240_000) throw IOException("Widget snapshot too large")
            val output = file.startWrite()
            try {
                output.write(data)
                file.finishWrite(output)
            } catch (error: IOException) {
                file.failWrite(output)
                throw error
            }
        } catch (_: IOException) {
            clear(context)
            return false
        }
        val preferences = visibility(context)
        if (preferences.getString("scope", null) != scope &&
            !preferences.edit().putString("scope", scope).commit()
        ) {
            clear(context)
            return false
        }
        canReadCache = true
        refresh(context)
        return true
    }

    fun refresh(context: Context) {
        val manager = AppWidgetManager.getInstance(context)
        val snapshot = read(context)
        providers.forEach { (kind, provider) ->
            manager.getAppWidgetIds(ComponentName(context, provider)).forEach {
                render(context, manager, it, kind, snapshot)
            }
        }
        scheduleMidnight(context)
    }

    fun scheduleMidnight(context: Context) {
        val alarm = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        val intent = Intent(context, AgendaWidget::class.java).setAction(MIDNIGHT)
        val tick = PendingIntent.getBroadcast(context, 0, intent, PendingIntent.FLAG_IMMUTABLE)
        val manager = AppWidgetManager.getInstance(context)
        if (providers.values.none { manager.getAppWidgetIds(ComponentName(context, it)).isNotEmpty() }) {
            alarm.cancel(tick)
            return
        }
        val midnight = Calendar.getInstance().apply {
            add(Calendar.DAY_OF_MONTH, 1)
            set(Calendar.HOUR_OF_DAY, 0)
            set(Calendar.MINUTE, 0)
            set(Calendar.SECOND, 0)
            set(Calendar.MILLISECOND, 0)
        }
        alarm.set(AlarmManager.RTC, midnight.timeInMillis, tick)
    }

    private fun stamp(): Long {
        val local = Calendar.getInstance()
        val utc = Calendar.getInstance(TimeZone.getTimeZone("UTC")).apply {
            clear()
            set(local.get(Calendar.YEAR), local.get(Calendar.MONTH), local.get(Calendar.DAY_OF_MONTH))
        }
        return (utc.timeInMillis / MILLIS_PER_DAY - PACE_EPOCH_DAY) * MINUTES +
            local.get(Calendar.HOUR_OF_DAY) * 60 + local.get(Calendar.MINUTE)
    }

    private fun clock(minute: Long): String {
        val value = (minute % MINUTES + MINUTES) % MINUTES
        return String.format(Locale.ROOT, "%02d:%02d", value / 60, value % 60)
    }

    private fun date(day: Long): String {
        val utc = Calendar.getInstance(TimeZone.getTimeZone("UTC")).apply {
            timeInMillis = (day + PACE_EPOCH_DAY) * MILLIS_PER_DAY
        }
        return "${utc.get(Calendar.MONTH) + 1}月${utc.get(Calendar.DAY_OF_MONTH)}日"
    }

    private fun updated(snapshot: JSONObject): String {
        val local = Calendar.getInstance().apply {
            timeInMillis = snapshot.optLong("updatedAt")
        }
        return "更新 ${local.get(Calendar.MONTH) + 1}/${local.get(Calendar.DAY_OF_MONTH)} " +
            clock((local.get(Calendar.HOUR_OF_DAY) * 60 + local.get(Calendar.MINUTE)).toLong())
    }

    private fun objects(items: JSONArray?) = (0 until (items?.length() ?: 0)).mapNotNull {
        items?.optJSONObject(it)
    }

    private data class Palette(
        val background: Int, val ink: Int, val secondary: Int,
        val overdue: Int, val today: Int, val soon: Int, val week: Int, val accent: Int, val panel: Int,
    )

    private fun palette(context: Context, snapshot: JSONObject?): Palette {
        val systemDark = context.resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK ==
            Configuration.UI_MODE_NIGHT_YES
        val theme = snapshot?.optString("theme").orEmpty()
        val dark = theme == "dark" || (snapshot?.optBoolean("followSystem", true) != false && systemDark)
        val background = when {
            dark -> R.drawable.pace_widget_card_dark
            theme == "warm" -> R.drawable.pace_widget_card_warm
            theme == "green" -> R.drawable.pace_widget_card_green
            else -> R.drawable.pace_widget_card_cool
        }
        return if (dark) Palette(background, Color.rgb(242, 246, 253), Color.rgb(192, 205, 224),
            Color.rgb(255, 158, 158), Color.rgb(255, 158, 158), Color.rgb(255, 211, 138), Color.rgb(156, 196, 255), Color.rgb(156, 196, 255), R.drawable.pace_focus_panel_dark)
        else {
            val accent = when (theme) {
                "warm" -> Color.rgb(145, 76, 30)
                "green" -> Color.rgb(35, 104, 71)
                else -> Color.rgb(49, 95, 173)
            }
            Palette(background, Color.rgb(22, 35, 53), Color.rgb(67, 85, 109),
                Color.rgb(156, 36, 45), Color.rgb(156, 36, 45), Color.rgb(129, 76, 0), accent, accent, when (theme) {
                    "warm" -> R.drawable.pace_focus_panel_warm
                    "green" -> R.drawable.pace_focus_panel_green
                    else -> R.drawable.pace_focus_panel_cool
                })
        }
    }

    fun render(context: Context, manager: AppWidgetManager, id: Int, kind: String, snapshot: JSONObject?) {
        val options = manager.getAppWidgetOptions(id)
        val colors = palette(context, snapshot)
        val views = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            @Suppress("DEPRECATION")
            val sizes = options.getParcelableArrayList<SizeF>(AppWidgetManager.OPTION_APPWIDGET_SIZES)
            if (!sizes.isNullOrEmpty()) {
                RemoteViews(sizes.associateWith { size ->
                    content(context, id, kind, snapshot, size.width.toInt(), size.height.toInt(), colors)
                })
            } else {
                content(context, id, kind, snapshot,
                    options.getInt(AppWidgetManager.OPTION_APPWIDGET_MIN_WIDTH, 110),
                    options.getInt(AppWidgetManager.OPTION_APPWIDGET_MIN_HEIGHT, 100), colors)
            }
        } else {
            content(context, id, kind, snapshot,
                options.getInt(AppWidgetManager.OPTION_APPWIDGET_MIN_WIDTH, 110),
                options.getInt(AppWidgetManager.OPTION_APPWIDGET_MIN_HEIGHT, 100), colors)
        }
        manager.updateAppWidget(id, views)
    }

    private fun content(context: Context, id: Int, kind: String, snapshot: JSONObject?,
                        width: Int, height: Int, colors: Palette): RemoteViews {
        if (kind == "agenda-grid" && Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            val scope = snapshot?.optString("scope").orEmpty()
            val grid = AgendaGridViews.create(context, snapshot, stamp(), width, height, colors.background) {
                eventId -> link(context, id, kind, scope, eventId)
            }
            if (grid != null) return grid
        }
        if (kind == "countdowns" || kind == "deadlines") {
            return focusContent(context, id, kind, snapshot, width, height, colors)
        }
        return dashboardContent(context, id, kind, snapshot, width, height, colors)
    }

    private fun dashboardContent(context: Context, widget: Int, kind: String,
                                 snapshot: JSONObject?, width: Int, height: Int,
                                 colors: Palette): RemoteViews {
        val small = width < 240
        val tiny = small && height < 110
        val largeText = context.resources.configuration.fontScale >= 1.45f
        val week = !small && height >= 230 && kind == "agenda"
        val now = stamp()
        val day = Math.floorDiv(now, MINUTES)
        val scope = snapshot?.optString("scope").orEmpty()
        val views = RemoteViews(context.packageName,
            if (small) R.layout.pace_widget_dashboard_small else R.layout.pace_widget_dashboard_wide)
        views.setInt(R.id.widget_card, "setBackgroundResource", colors.background)
        views.setTextViewText(R.id.widget_title, if (week) "滚动日程" else titles.getValue(kind))
        views.setTextColor(R.id.widget_title, colors.ink)
        views.setTextViewText(R.id.widget_update, snapshot?.let { updated(it) }.orEmpty())
        views.setTextColor(R.id.widget_update, colors.secondary)
        views.setViewVisibility(R.id.widget_update, if (small || largeText) View.GONE else View.VISIBLE)
        views.setOnClickPendingIntent(R.id.widget_header, link(context, widget, kind, scope, null))
        views.removeAllViews(R.id.widget_rows)
        val covered = snapshot != null && day in snapshot.optLong("firstDay")..snapshot.optLong("lastDay")
        val agenda = kind == "agenda" || kind == "agenda-grid"
        val entries = if (agenda && covered) objects(snapshot?.optJSONArray("agenda"))
            .filter { it.getLong("end") > now }
            .sortedWith(compareBy<JSONObject> { it.getLong("start") }.thenBy { it.getLong("id") })
        else if (!agenda) objects(snapshot?.optJSONArray("tasks")) else emptyList()
        // Spotlight an ongoing or upcoming timed event, ahead of an all-day
        // event, but keep today's all-day event before tomorrow's timed event.
        val todayEntries = if (agenda) entries.filter { it.getLong("start") < (day + 1) * MINUTES }
            else emptyList()
        val hero = if (agenda) todayEntries.firstOrNull { !it.optBoolean("allDay") }
            ?: todayEntries.firstOrNull() ?: entries.firstOrNull() else entries.firstOrNull()
        val total = snapshot?.optInt("taskCount", entries.size) ?: 0
        val complete = snapshot?.takeIf { it.has("completedTaskCount") }?.optInt("completedTaskCount")
            ?.takeIf { it >= 0 }
        val showHero = if (agenda) hero != null else snapshot != null
        views.setViewVisibility(R.id.widget_focus_hero, if (showHero) View.VISIBLE else View.GONE)
        views.setViewVisibility(R.id.widget_focus_empty, if (showHero) View.GONE else View.VISIBLE)
        views.setTextColor(R.id.widget_focus_empty, colors.secondary)
        views.setTextViewText(R.id.widget_focus_empty, when {
            snapshot == null -> "打开步调查看"
            !covered && agenda -> "打开步调更新日程"
            else -> "接下来没有安排"
        })
        views.setOnClickPendingIntent(R.id.widget_focus_empty, link(context, widget, kind, scope, null))
        if (!small) {
            val dayCounts = snapshot?.optJSONObject("dayCounts")
            val showWeek = week && covered && dayCounts != null
            views.setViewVisibility(R.id.widget_week, if (showWeek) View.VISIBLE else View.GONE)
            views.removeAllViews(R.id.widget_week)
            if (showWeek) for (offset in -1L..5L) {
                val d = day + offset
                val cell = RemoteViews(context.packageName, R.layout.pace_widget_day_cell)
                val label = if (offset == 0L) "今天" else {
                    val full = date(d).replace("月", "/").replace("日", "")
                    if (largeText && !full.endsWith("/1")) full.substringAfter("/") else full
                }
                cell.setTextViewText(R.id.widget_day_label, label)
                val count = dayCounts!!.optInt(d.toString(), -1)
                cell.setTextViewText(R.id.widget_day_count, when (count) {
                    -1 -> "—"; 0 -> ""; 1 -> "●"; 2 -> "●●"; else -> "●●+"
                })
                cell.setTextColor(R.id.widget_day_label, if (offset == 0L) colors.accent else colors.ink)
                cell.setTextColor(R.id.widget_day_count, colors.secondary)
                if (offset == 0L) cell.setInt(R.id.widget_day_cell, "setBackgroundResource", colors.panel)
                cell.setOnClickPendingIntent(R.id.widget_day_cell, link(context, widget, kind, scope, null))
                views.addView(R.id.widget_week, cell)
            }
        }
        val denominator = if (!agenda && complete != null) total.toLong() + complete else 0L
        val progress = denominator > 0 && !tiny && height >= (if (largeText && small) 155 else 125)
        val bar = when (colors.panel) {
            R.drawable.pace_focus_panel_warm -> R.id.widget_progress_warm
            R.drawable.pace_focus_panel_green -> R.id.widget_progress_green
            R.drawable.pace_focus_panel_dark -> R.id.widget_progress_dark
            else -> R.id.widget_progress_cool
        }
        for (id in listOf(R.id.widget_progress_cool, R.id.widget_progress_warm,
            R.id.widget_progress_green, R.id.widget_progress_dark)) {
            views.setViewVisibility(id, if (progress && id == bar) View.VISIBLE else View.GONE)
        }
        if (progress) views.setProgressBar(bar, 100,
            (complete!!.toLong() * 100 / denominator).toInt().coerceIn(0, 100), false)
        if (!showHero) return views
        if (tiny || (largeText && small && height < 155)) {
            val pad = (4 * context.resources.displayMetrics.density).toInt()
            views.setViewPadding(R.id.widget_card, pad, pad, pad, pad)
            views.setViewVisibility(R.id.widget_header, View.GONE)
            views.setTextViewTextSize(R.id.widget_focus_title, TypedValue.COMPLEX_UNIT_SP, 11f)
            views.setTextViewTextSize(R.id.widget_focus_date, TypedValue.COMPLEX_UNIT_SP, 9f)
        }
        val number: String
        val unit: String
        val title: String
        val detail: String
        val status: String
        if (agenda) {
            val event = hero!!
            val start = event.getLong("start")
            number = if (event.optBoolean("allDay")) "全天" else if (start < day * MINUTES) "跨日" else clock(start)
            unit = ""
            title = event.getString("title")
            detail = agendaLabel(event, now, day).trim()
            status = if (todayEntries.isEmpty()) date(Math.floorDiv(start, MINUTES)) else "今日安排"
        } else {
            number = total.toString()
            unit = "项待办"
            title = hero?.getString("title") ?: if (complete != null && complete > 0) "全部待办已完成" else "还没有待办"
            detail = if (complete != null && denominator > 0)
                if (largeText) "完成 ${complete}/${denominator}" else "全部任务 ${complete}/${denominator} 已完成"
                else hero?.let { taskLabel(it, now, day, false).trim() }.orEmpty()
            status = hero?.let { taskLabel(it, now, day, false).trim() }.orEmpty()
        }
        val size = when {
            tiny -> if (agenda) 23f else 25f
            small -> if (agenda) 30f else 38f
            else -> if (agenda) 34f else 44f
        }
        views.setTextViewTextSize(R.id.widget_focus_number, TypedValue.COMPLEX_UNIT_SP, size)
        views.setTextViewText(R.id.widget_focus_number, number)
        views.setTextViewText(R.id.widget_focus_unit, unit)
        views.setViewVisibility(R.id.widget_focus_unit, if (unit.isEmpty()) View.GONE else View.VISIBLE)
        views.setTextViewText(R.id.widget_focus_title, title)
        views.setTextViewText(R.id.widget_focus_date, detail)
        views.setTextViewText(R.id.widget_focus_status, status)
        views.setViewVisibility(R.id.widget_focus_status, if (small || largeText || status.isBlank()) View.GONE else View.VISIBLE)
        views.setViewVisibility(R.id.widget_focus_date, if (tiny && largeText) View.GONE else View.VISIBLE)
        views.setTextColor(R.id.widget_focus_number, colors.accent)
        views.setTextColor(R.id.widget_focus_unit, colors.accent)
        views.setTextColor(R.id.widget_focus_status, colors.secondary)
        views.setTextColor(R.id.widget_focus_title, colors.ink)
        views.setTextColor(R.id.widget_focus_date, colors.secondary)
        views.setOnClickPendingIntent(R.id.widget_focus_hero,
            link(context, widget, kind, scope, hero?.getLong("id")))
        if (!small) views.setInt(R.id.widget_focus_hero, "setBackgroundResource", colors.panel)
        val rows = if (largeText) ((height - (if (week) 192 else 153)) / 65).coerceIn(0, 3)
            else ((height - (if (week) 150 else if (progress) 119 else 114)) / 47).coerceIn(0, 5)
        if (!small) for (entry in entries.filter { it !== hero }.take(rows)) {
            val row = RemoteViews(context.packageName, R.layout.pace_widget_dashboard_row)
            row.setInt(R.id.widget_row, "setBackgroundResource", colors.panel)
            row.setTextViewText(R.id.widget_row_title, entry.getString("title"))
            row.setTextViewText(R.id.widget_focus_date, if (agenda) agendaLabel(entry, now, day).trim()
                else taskLabel(entry, now, day, false).trim())
            row.setTextViewText(R.id.widget_status, if (agenda && entry.optBoolean("allDay")) "全天" else "")
            row.setTextColor(R.id.widget_row_title, colors.ink)
            row.setTextColor(R.id.widget_focus_date, colors.secondary)
            row.setTextColor(R.id.widget_status, colors.accent)
            row.setOnClickPendingIntent(R.id.widget_row, link(context, widget, kind, scope, entry.getLong("id")))
            views.addView(R.id.widget_rows, row)
        }
        return views
    }

    private data class Focus(val id: Long, val title: String, val days: Long,
                             val status: String, val date: String, val tint: Int)

    private fun focusContent(context: Context, widget: Int, kind: String, snapshot: JSONObject?,
                             width: Int, height: Int, colors: Palette): RemoteViews {
        val countdown = kind == "countdowns"
        val small = width < 240
        val compact = height < 155
        val now = stamp()
        val today = Math.floorDiv(now, MINUTES)
        val scope = snapshot?.optString("scope").orEmpty()
        val views = RemoteViews(context.packageName,
            if (small) R.layout.pace_widget_focus_small else R.layout.pace_widget_focus_wide)
        views.setInt(R.id.widget_card, "setBackgroundResource", colors.background)
        views.setTextViewText(R.id.widget_title, titles.getValue(kind))
        views.setTextColor(R.id.widget_title, colors.ink)
        views.setTextViewText(R.id.widget_update, snapshot?.let { updated(it) }.orEmpty())
        views.setTextColor(R.id.widget_update, colors.secondary)
        views.setViewVisibility(R.id.widget_update, if (small) View.GONE else View.VISIBLE)
        views.setOnClickPendingIntent(R.id.widget_header, link(context, widget, kind, scope, null))
        views.removeAllViews(R.id.widget_rows)
        val items = if (countdown) {
            val entries = objects(snapshot?.optJSONArray("countdowns")).mapNotNull { row ->
                val id = row.optLong("id")
                val day = row.optLong("day", Long.MIN_VALUE)
                val title = row.optString("title")
                if (id > 0 && day != Long.MIN_VALUE && title.isNotBlank()) WidgetCountdown(id, day, title)
                else null
            }
            WidgetCountdown.ordered(entries, today).map { entry ->
                val days = entry.day - today
                Focus(entry.id, entry.title, kotlin.math.abs(days),
                    when { days < 0 -> "已过去"; days == 0L -> "就在今天"; else -> "还有" },
                    date(entry.day), if (days < 0) colors.secondary else colors.accent)
            }
        } else {
            objects(snapshot?.optJSONArray("tasks")).filter { it.has("due") }
                .sortedWith(compareBy<JSONObject> { it.getLong("due") }.thenBy { it.getLong("id") })
                .map { item ->
                    val due = item.getLong("due")
                    val dueDay = Math.floorDiv(due, MINUTES)
                    val days = dueDay - today
                    val status = when { due < now -> "已逾期"; days == 0L -> "今天截止"; else -> "剩余" }
                    val tint = when {
                        due < now -> colors.overdue
                        days == 0L -> colors.today
                        days <= 2 -> colors.soon
                        days <= 7 -> colors.week
                        else -> colors.secondary
                    }
                    Focus(item.getLong("id"), item.getString("title"), kotlin.math.abs(days),
                        status, date(dueDay) + " " + clock(due), tint)
                }
        }
        val hero = items.firstOrNull()
        views.setViewVisibility(R.id.widget_focus_empty, if (hero == null) View.VISIBLE else View.GONE)
        views.setViewVisibility(R.id.widget_focus_hero, if (hero == null) View.GONE else View.VISIBLE)
        if (hero == null) {
            views.setTextColor(R.id.widget_focus_empty, colors.secondary)
            views.setTextViewText(R.id.widget_focus_empty, if (snapshot == null) "打开步调查看"
                else if (countdown) "还没有倒数日" else "没有待办截止日期")
            views.setOnClickPendingIntent(R.id.widget_focus_empty, link(context, widget, kind, scope, null))
            return views
        }
        val tiny = small && height < 110
        if (tiny) {
            val pad = (4 * context.resources.displayMetrics.density).toInt()
            views.setViewPadding(R.id.widget_card, pad, pad, pad, pad)
            views.setViewVisibility(R.id.widget_header, View.GONE)
            views.setTextViewTextSize(R.id.widget_focus_title, TypedValue.COMPLEX_UNIT_SP, 11f)
            views.setTextViewTextSize(R.id.widget_focus_date, TypedValue.COMPLEX_UNIT_SP, 9f)
        }
        val size = when {
            tiny -> 20f
            small && compact -> 32f
            small -> 40f
            compact -> 34f
            else -> 48f
        }
        views.setTextViewTextSize(R.id.widget_focus_number, TypedValue.COMPLEX_UNIT_SP,
            if (hero.days >= 1000) size * 0.64f else size)
        views.setTextViewText(R.id.widget_focus_number, hero.days.toString())
        views.setTextViewText(R.id.widget_focus_unit, if (tiny) "天·${hero.status}" else if (small) "天\n${hero.status}" else "天")
        views.setTextViewText(R.id.widget_focus_title, hero.title)
        views.setTextViewText(R.id.widget_focus_date, if (small && width < 155) hero.date.replace("月", "/").replace("日", "") else hero.date)
        views.setTextViewText(R.id.widget_focus_status, hero.status)
        views.setViewVisibility(R.id.widget_focus_status, if (small) View.GONE else View.VISIBLE)
        views.setTextColor(R.id.widget_focus_number, hero.tint)
        views.setTextColor(R.id.widget_focus_unit, hero.tint)
        views.setTextColor(R.id.widget_focus_status, hero.tint)
        views.setTextColor(R.id.widget_focus_title, colors.ink)
        views.setTextColor(R.id.widget_focus_date, colors.secondary)
        views.setOnClickPendingIntent(R.id.widget_focus_hero, link(context, widget, kind, scope, hero.id))
        if (!small) views.setInt(R.id.widget_focus_hero, "setBackgroundResource", colors.panel)
        val rowCount = ((height - 132) / 47).coerceIn(0, 6)
        if (!small) for (item in items.drop(1).take(rowCount)) {
            val row = RemoteViews(context.packageName, R.layout.pace_widget_focus_row)
            row.setInt(R.id.widget_row, "setBackgroundResource", colors.panel)
            row.setTextViewText(R.id.widget_row_title, item.title)
            row.setTextViewText(R.id.widget_focus_date, item.date)
            row.setTextViewText(R.id.widget_status, "${item.status} ${item.days}天")
            row.setTextColor(R.id.widget_row_title, colors.ink)
            row.setTextColor(R.id.widget_focus_date, colors.secondary)
            row.setTextColor(R.id.widget_status, item.tint)
            row.setOnClickPendingIntent(R.id.widget_row, link(context, widget, kind, scope, item.id))
            views.addView(R.id.widget_rows, row)
        }
        return views
    }

    private fun agendaLabel(item: JSONObject, now: Long, day: Long): String {
        val start = item.getLong("start")
        val dateLabel = if (start >= (day + 1) * MINUTES) date(Math.floorDiv(start, MINUTES)) + " " else ""
        if (item.optBoolean("allDay")) return dateLabel + "全天  "
        val end = item.getLong("end")
        val startLabel = if (start < day * MINUTES) "延续" else clock(start)
        val eventDay = maxOf(day, Math.floorDiv(start, MINUTES))
        val endLabel = if (end >= (eventDay + 1) * MINUTES) "跨日" else clock(end)
        val state = when {
            end <= now -> "已结束"
            start <= now -> "进行中"
            else -> "待开始"
        }
        return "$dateLabel$startLabel–$endLabel $state  "
    }

    private fun taskLabel(item: JSONObject, now: Long, day: Long, countdown: Boolean): String {
        if (!item.has("due")) return ""
        val due = Math.floorDiv(item.getLong("due"), MINUTES)
        val remaining = due - day
        return when {
            remaining < 0 -> "逾期${-remaining}天  "
            remaining == 0L && item.getLong("due") < now -> "今日已逾期  "
            remaining == 0L -> "今天  "
            countdown -> "剩余${remaining}天  "
            else -> "${date(due)}  "
        }
    }

    private fun addRow(context: Context, root: RemoteViews, status: String, title: String,
                       statusColor: Int, titleColor: Int, action: PendingIntent?, small: Boolean) {
        val layout = if (small) R.layout.pace_widget_row_compact else R.layout.pace_widget_row
        val row = RemoteViews(context.packageName, layout)
        row.setTextViewText(R.id.widget_status, status)
        row.setTextViewText(R.id.widget_row_title, title)
        row.setTextColor(R.id.widget_status, statusColor)
        row.setTextColor(R.id.widget_row_title, titleColor)
        if (action != null) row.setOnClickPendingIntent(R.id.widget_row, action)
        root.addView(R.id.widget_rows, row)
    }

    private fun link(context: Context, widget: Int, kind: String, scope: String, id: Long?): PendingIntent {
        val uri = Uri.Builder().scheme("pace-widget").authority(nonce(context))
            .appendPath(widget.toString()).appendPath(kind).appendPath(scope.ifEmpty { "-" })
            .appendPath(id?.toString() ?: "-").build()
        val intent = Intent(context, MainActivity::class.java)
            .setAction(OPEN)
            .addCategory(uri.toString())
            .putExtra(LINK, uri.toString())
            .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
        return PendingIntent.getActivity(context, 0, intent, PendingIntent.FLAG_IMMUTABLE)
    }

    class Bridge : FlutterPlugin, ActivityAware, PluginRegistry.NewIntentListener {
        private lateinit var context: Context
        private lateinit var channel: MethodChannel
        private var activity: ActivityPluginBinding? = null
        private val taps = ArrayDeque<Map<String, Any>>()

        override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
            context = binding.applicationContext
            channel = MethodChannel(binding.binaryMessenger, "pace/desktop_widgets")
            channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "publish" -> {
                        val payload = call.arguments as? Map<*, *>
                        result.success(payload != null && publish(context, payload))
                    }
                    "clear" -> result.success(clear(context))
                    "takeOpen" -> result.success(taps.removeFirstOrNull())
                    else -> result.notImplemented()
                }
            }
        }

        override fun onAttachedToActivity(binding: ActivityPluginBinding) {
            activity = binding
            binding.addOnNewIntentListener(this)
            binding.activity.intent?.let(::onNewIntent)
        }

        override fun onNewIntent(intent: Intent): Boolean {
            if (intent.action != OPEN) return false
            val uri = intent.getStringExtra(LINK)?.let(Uri::parse) ?: return false
            if (uri.scheme != "pace-widget" || uri.authority != nonce(context)) return false
            val parts = uri.pathSegments
            if (parts.size != 4 || parts[1] !in providers) return false
            intent.removeExtra(LINK)
            val id = parts[3].toLongOrNull()
            if (parts[2] == "-" && id == null) return false
            if (taps.size >= 8) taps.removeFirst()
            taps.addLast(buildMap {
                put("kind", parts[1])
                put("scope", parts[2])
                if (id != null) put("id", id)
            })
            channel.invokeMethod("openReady", null)
            return true
        }

        override fun onDetachedFromActivity() {
            activity?.removeOnNewIntentListener(this)
            activity = null
        }

        override fun onDetachedFromActivityForConfigChanges() = onDetachedFromActivity()
        override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) =
            onAttachedToActivity(binding)

        override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
            channel.setMethodCallHandler(null)
            taps.clear()
        }
    }
}
