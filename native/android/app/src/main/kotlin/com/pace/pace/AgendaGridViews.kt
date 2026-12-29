package com.pace.pace

import android.app.PendingIntent
import android.content.Context
import android.content.res.ColorStateList
import android.graphics.Color
import android.os.Build
import android.util.TypedValue
import android.view.Gravity
import android.widget.RemoteViews
import androidx.annotation.RequiresApi
import org.json.JSONObject
import java.util.Calendar
import java.util.Locale
import java.util.TimeZone

@RequiresApi(Build.VERSION_CODES.S)
internal object AgendaGridViews {
    private const val Dp = TypedValue.COMPLEX_UNIT_DIP
    private const val Sp = TypedValue.COMPLEX_UNIT_SP
    private const val Day = AgendaGridProjection.DAY
    private const val EpochDay = 20787L

    fun create(
        context: Context, snapshot: JSONObject?, now: Long, width: Int, height: Int,
        background: Int, action: (Long?) -> PendingIntent,
    ): RemoteViews? {
        val fontScale = context.resources.configuration.fontScale
        val columns = AgendaGridProjection.columns(width, height, fontScale)
        if (columns == 0) return null

        val theme = when (background) {
            R.drawable.pace_widget_card_warm -> Theme("#492E24", "#73513D", "#963F22", "#F4D3B8", "#D5BBA6", "#FCE2CC", "#A34F2E", "#80611F", "#FFFFFF", "#B92C4C")
            R.drawable.pace_widget_card_green -> Theme("#1C4237", "#435E52", "#205C43", "#BFE0C9", "#AACBB5", "#D4EBD9", "#267554", "#3D687C", "#FFFFFF", "#B92C4C")
            R.drawable.pace_widget_card_dark -> Theme("#ECF4F4", "#B6C9CE", "#B3E0FF", "#435D80", "#516478", "#344964", "#79B8EF", "#B1A2EE", "#182435", "#FF9B9B")
            else -> Theme("#1D3743", "#405B67", "#184E80", "#C3DCFF", "#BBCDE3", "#DCEBFF", "#2868A8", "#6756A6", "#FFFFFF", "#B92C4C")
        }
        val view = RemoteViews(context.packageName, R.layout.pace_widget_agenda_grid)
        view.setInt(R.id.agenda_grid_card, "setBackgroundResource", background)
        view.setOnClickPendingIntent(R.id.agenda_grid_card, action(null))
        view.removeAllViews(R.id.agenda_grid_card)
        val board = Board(context.packageName, view)
        val left = 8f
        val right = width - 8f
        val headerHeight = maxOf(27f, 19f * fontScale)
        val labelHeight = maxOf(19f, 13f * fontScale)
        val headerWidth = if (columns == 1) right - left else (right - left) * .55f
        board.text(left, 4f, headerWidth, headerHeight, "日程视图", theme.ink, 15f, action = action(null))
        val today = Math.floorDiv(now, Day)
        val firstCovered = snapshot?.optLong("agendaGridFirstDay", snapshot.optLong("firstDay"))
        val lastCovered = snapshot?.optLong("lastDay")
        if (snapshot == null || firstCovered == null || lastCovered == null || today !in firstCovered..lastCovered) {
            board.text(left, headerHeight + 8, right - left, labelHeight + 8,
                if (snapshot == null) "打开步调查看" else "打开步调更新日程", theme.muted, 13f, action = action(null))
            return view
        }

        val axis = left + maxOf(31f, 24f * fontScale)
        val columnWidth = (right - axis) / columns
        val events = events(snapshot)
        val lanes = (columnWidth / maxOf(13f, fontScale * 12f)).toInt().coerceIn(1, 3)
        val grid = AgendaGridProjection.project(events, now, columns, if (height >= 230) 2 else 1, lanes)
        val lastDay = grid.firstDay + columns - 1
        val heading = if (columns == 1) "今天 ${date(today)}" else "${date(grid.firstDay)}–${date(lastDay)}"
        if (columns > 1) board.text(left + headerWidth, 4f, right - left - headerWidth, headerHeight,
            heading, theme.muted, 10f, gravity = Gravity.END or Gravity.CENTER_VERTICAL, action = action(null))
        val headerBottom = headerHeight + 5
        val bandSize = maxOf(15f, 12f * fontScale)
        val bandCount = (grid.bands.maxOfOrNull { it.row } ?: -1) + 1
        val plotTop = headerBottom + labelHeight + bandCount * bandSize + 3
        val plotBottom = height - labelHeight - 5
        val plotHeight = plotBottom - plotTop
        if (plotHeight < 36) return null
        val rendererFloor = maxOf(2f, fontScale)

        for (column in 0 until columns) {
            val day = grid.firstDay + column
            val x = axis + column * columnWidth
            val available = day in firstCovered..lastCovered
            val label = when {
                columns == 1 -> heading
                day == today -> "今天"
                else -> date(day)
            }
            if (day == today || !available) {
                board.shape(x, plotTop, columnWidth, plotHeight, if (available) theme.today else theme.line)
            }
            val dateDescription = date(day) + if (day == today) "，今天" else if (!available) "，无缓存" else ""
            board.text(x + 1, headerBottom, columnWidth - 2, labelHeight, label,
                if (day == today) theme.accent else theme.muted, 10f, gravity = Gravity.CENTER,
                fill = if (day == today) theme.tint else null, description = dateDescription)
            if (!available) board.text(x, plotTop + 3, columnWidth, labelHeight, "—", theme.muted, 10f, gravity = Gravity.CENTER)
            board.shape(x, plotTop, 1f, plotHeight, theme.line)
        }
        board.shape(right, plotTop, 1f, plotHeight, theme.line)
        val hourStep = when {
            plotHeight >= 260f * fontScale -> 60
            plotHeight >= 125f * fontScale -> 120
            else -> 180
        }
        fun y(minute: Int): Float = plotTop + (minute - grid.from).toFloat() * plotHeight / (grid.until - grid.from)
        for (minute in grid.from until grid.until step hourStep) {
            val y = y(minute)
            board.text(left, y, axis - left - 3, labelHeight, clock(minute.toLong()), theme.muted, 9f)
            board.shape(axis, y, right - axis, 1f, theme.line)
        }
        board.shape(axis, plotBottom, right - axis, 1f, theme.line)
        if (bandCount != 0) board.text(left, headerBottom + labelHeight, axis - left - 2,
            bandSize, "全天", theme.muted, 9f, description = "全天和跨天日程")
        for (band in grid.bands) {
            val x = axis + band.firstColumn * columnWidth + 1
            val y = headerBottom + labelHeight + band.row * bandSize + 1
            val span = (band.lastColumn - band.firstColumn + 1) * columnWidth - 2
            board.event(x, y, span, bandSize - 2, band.event,
                if (band.event.allDay) band.event.title else "跨天 ${band.event.title}", theme, action(band.event.id))
        }
        // Bound the RemoteViews parcel and give every date space for its earliest events.
        val visible = grid.blocks.groupBy { it.column }.values.flatMap { it.take((28 / columns).coerceAtMost(11)) }
        for (block in visible) {
            val laneWidth = (columnWidth - 1) / block.lanes
            val x = axis + block.column * columnWidth + block.lane * laneWidth + 1
            val y = y(block.from)
            val blockHeight = (y(block.until) - y).coerceAtLeast(rendererFloor).coerceAtMost(plotBottom - y)
            val title = when {
                blockHeight < 10 * fontScale || laneWidth < 13 * fontScale -> ""
                blockHeight >= 31 * fontScale && laneWidth >= 68 * fontScale ->
                    "${block.event.title}\n${clock(block.event.start)}–${clock(block.event.end)}"
                else -> block.event.title
            }
            board.event(x, y, laneWidth - 1, blockHeight, block.event, title, theme, action(block.event.id))
        }
        val minute = Math.floorMod(now, Day).toInt()
        if (minute in grid.from until grid.until) {
            val x = axis + columnWidth * (today - grid.firstDay).toInt()
            val y = y(minute)
            board.shape(x, y - 1f, columnWidth, 4f, theme.nowHalo)
            board.shape(x, y, columnWidth, 2f, theme.now)
            board.shape(x - 2, y - 2f, 6f, 6f, theme.now, rounded = true,
                description = "现在 ${clock(now)}")
        } else {
            val x = axis + columnWidth * (today - grid.firstDay).toInt()
            val before = minute < grid.from
            board.text(x, if (before) plotTop else plotBottom - labelHeight, columnWidth,
                labelHeight, if (before) "↑" else "↓", theme.now, 10f, gravity = Gravity.END,
                description = "现在 ${clock(now)}，位于图示时段${if (before) "之前" else "之后"}")
        }

        val counts = snapshot.optJSONObject("dayCounts")
        val cachedDays = maxOf(grid.firstDay, firstCovered)..minOf(lastDay, lastCovered)
        val uncached = AgendaGridProjection.uncachedLowerBound(events, cachedDays) { day ->
            counts?.optInt(day.toString(), 0) ?: 0
        }
        val omitted = grid.omitted + grid.blocks.size - visible.size + uncached
        val status = when {
            omitted > 0 -> "另有 ${if (uncached > 0 && columns > 1) "至少 " else ""}$omitted 项未显示"
            grid.blocks.isEmpty() && grid.bands.isEmpty() && columns == 1 -> "今天没有安排"
            grid.blocks.isEmpty() && grid.bands.isEmpty() && grid.firstDay >= firstCovered && lastDay <= lastCovered -> "这几天没有安排"
            grid.firstDay < firstCovered || lastDay > lastCovered -> "部分日期暂无缓存"
            minute !in grid.from until grid.until -> "现在 ${clock(now)} · 时段外"
            else -> "${clock(grid.from.toLong())}–${clock(grid.until.toLong())}"
        }
        board.text(left, plotBottom + 3, right - left, labelHeight, status, theme.muted, 10f, action = action(null))
        return view
    }

    private fun events(snapshot: JSONObject): List<AgendaGridProjection.Event> = buildList {
        for (key in listOf("agenda", "agendaPrevious")) {
            val items = snapshot.optJSONArray(key) ?: continue
            for (i in 0 until items.length()) {
                val row = items.optJSONObject(i) ?: continue
                val id = row.optLong("id")
                val start = row.optLong("start", Long.MIN_VALUE)
                val end = row.optLong("end", Long.MIN_VALUE)
                val title = row.optString("title")
                if (id > 0 && start != Long.MIN_VALUE && end > start && title.isNotBlank()) {
                    add(AgendaGridProjection.Event(id, start, end, row.optBoolean("allDay"), title))
                }
            }
        }
    }.distinctBy { it.id }

    private fun date(day: Long): String {
        val value = Calendar.getInstance(TimeZone.getTimeZone("UTC"))
        value.timeInMillis = (day + EpochDay) * 86_400_000L
        return "${value.get(Calendar.MONTH) + 1}/${value.get(Calendar.DAY_OF_MONTH)}"
    }

    private fun clock(minute: Long): String {
        val value = Math.floorMod(minute, Day)
        return String.format(Locale.ROOT, "%02d:%02d", value / 60, value % 60)
    }

    private class Theme(ink: String, muted: String, accent: String, tint: String, line: String, today: String, event: String, band: String, eventInk: String, now: String) {
        val ink = Color.parseColor(ink)
        val muted = Color.parseColor(muted)
        val accent = Color.parseColor(accent)
        val tint = Color.parseColor(tint)
        val line = Color.parseColor(line)
        val today = Color.parseColor(today)
        val event = Color.parseColor(event)
        val band = Color.parseColor(band)
        val eventInk = Color.parseColor(eventInk)
        val now = Color.parseColor(now)
        val nowHalo = if (this.eventInk == Color.WHITE) Color.WHITE else Color.parseColor("#182435")
    }

    private class Board(private val pkg: String, private val view: RemoteViews) {
        fun shape(x: Float, y: Float, width: Float, height: Float, fill: Int,
                  rounded: Boolean = false, description: String? = null) {
            val piece = RemoteViews(pkg, R.layout.pace_widget_agenda_grid_piece)
            val id = R.id.agenda_grid_piece
            if (rounded) tint(piece, id, fill) else piece.setInt(id, "setBackgroundColor", fill)
            if (description != null) piece.setContentDescription(id, description)
            place(piece, id, x, y, width, height)
        }

        fun text(x: Float, y: Float, width: Float, height: Float, label: String,
                 ink: Int, size: Float, gravity: Int = Gravity.START or Gravity.CENTER_VERTICAL, fill: Int? = null,
                 description: String? = null, action: PendingIntent? = null) {
            val piece = RemoteViews(pkg, R.layout.pace_widget_agenda_grid_label)
            val id = R.id.agenda_grid_label
            piece.setTextViewText(id, label)
            piece.setTextViewTextSize(id, Sp, size)
            piece.setTextColor(id, ink)
            piece.setInt(id, "setGravity", gravity)
            if (fill != null) tint(piece, id, fill)
            if (description != null) piece.setContentDescription(id, description)
            if (action != null) piece.setOnClickPendingIntent(id, action)
            place(piece, id, x, y, width, height)
        }

        fun event(x: Float, y: Float, width: Float, height: Float,
                  event: AgendaGridProjection.Event, title: String, theme: Theme, action: PendingIntent) {
            val piece = RemoteViews(pkg, R.layout.pace_widget_agenda_grid_event)
            val id = R.id.agenda_grid_event
            piece.setTextViewText(id, title)
            piece.setTextColor(id, theme.eventInk)
            tint(piece, id, if (event.inBand) theme.band else theme.event)
            val time = when {
                event.allDay -> "全天，${date(event.firstDay)}–${date(event.lastDay)}"
                event.inBand -> "跨天，${date(event.firstDay)} ${clock(event.start)}–${date(Math.floorDiv(event.end, Day))} ${clock(event.end)}"
                else -> "${date(event.firstDay)} ${clock(event.start)}–${if (Math.floorMod(event.end, Day) == 0L) "24:00" else clock(event.end)}"
            }
            piece.setContentDescription(id, "${event.title}，$time")
            piece.setOnClickPendingIntent(id, action)
            place(piece, id, x, y, width, height)
        }

        private fun tint(piece: RemoteViews, id: Int, fill: Int) {
            piece.setInt(id, "setBackgroundResource", R.drawable.pace_widget_agenda_grid_piece)
            piece.setColorStateList(id, "setBackgroundTintList", ColorStateList.valueOf(fill))
        }

        private fun place(piece: RemoteViews, id: Int, x: Float, y: Float, width: Float, height: Float) {
            if (width <= 0 || height <= 0) return
            piece.setViewLayoutWidth(id, width, Dp)
            piece.setViewLayoutHeight(id, height, Dp)
            piece.setViewLayoutMargin(id, RemoteViews.MARGIN_LEFT, x, Dp)
            piece.setViewLayoutMargin(id, RemoteViews.MARGIN_TOP, y, Dp)
            view.addView(R.id.agenda_grid_card, piece)
        }
    }
}
