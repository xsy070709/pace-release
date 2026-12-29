package com.pace.pace

/** Calendar geometry uses local civil minutes; event ends are exclusive. */
internal object AgendaGridProjection {
    const val DAY = 1_440L

    data class Event(val id: Long, val start: Long, val end: Long, val allDay: Boolean, val title: String) {
        val firstDay get() = Math.floorDiv(start, DAY)
        val lastDay get() = Math.floorDiv(end - 1, DAY)
        val inBand get() = allDay || firstDay != lastDay
    }

    data class Band(val event: Event, val firstColumn: Int, val lastColumn: Int, val row: Int)
    data class Block(val event: Event, val column: Int, val from: Int, val until: Int, val lane: Int, val lanes: Int)
    data class Grid(
        val firstDay: Long,
        val columns: Int,
        val from: Int,
        val until: Int,
        val bands: List<Band>,
        val blocks: List<Block>,
        val omitted: Int,
    )

    fun columns(width: Int, height: Int, fontScale: Float): Int = when {
        width >= 265 && height >= 230 && (fontScale < 1.45f || width >= 395) -> 7
        width >= 225 && height >= 140 && (fontScale < 1.45f || width >= 320) -> 3
        width >= 200 && height >= 125 -> 1
        else -> 0
    }

    fun project(events: List<Event>, now: Long, columns: Int, bandRows: Int, laneLimit: Int): Grid {
        val today = Math.floorDiv(now, DAY)
        val first = if (columns == 7) today - 1 else today
        val last = first + columns - 1
        val included = events.filter { it.end > it.start && it.firstDay <= last && it.lastDay >= first }
            .sortedWith(compareBy<Event> { it.start }.thenBy { it.id })
        val bandEnds = LongArray(bandRows) { first - 1 }
        val bands = ArrayList<Band>()
        val timed = included.filterNot { it.inBand }
        val (from, until) = timeWindow(timed, now, today)
        for (event in included.filter { it.inBand }) {
            val visibleStart = maxOf(event.firstDay, first)
            val row = bandEnds.indexOfFirst { it < visibleStart }
            if (row < 0) continue
            bands += Band(event, (visibleStart - first).toInt(),
                (minOf(event.lastDay, last) - first).toInt(), row)
            bandEnds[row] = event.lastDay
        }

        val blocks = ArrayList<Block>()
        for (column in 0 until columns) {
            val origin = (first + column) * DAY
            val ends = IntArray(laneLimit) { from }
            val cluster = ArrayList<Block>()
            var clusterEnd = from
            var clusterLanes = 0
            fun flush() {
                blocks += cluster.map { it.copy(lanes = clusterLanes) }
                cluster.clear()
                clusterLanes = 0
            }
            for (event in timed.filter { it.firstDay == first + column }) {
                val start = (event.start - origin).toInt().coerceAtLeast(from)
                val end = (event.end - origin).toInt().coerceAtMost(until)
                if (end <= start) continue
                if (start >= clusterEnd) flush()
                val lane = ends.indexOfFirst { it <= start }
                if (lane < 0) continue
                cluster += Block(event, column, start, end, lane, 0)
                ends[lane] = end
                clusterEnd = maxOf(clusterEnd, end)
                clusterLanes = maxOf(clusterLanes, lane + 1)
            }
            flush()
        }
        return Grid(first, columns, from, until, bands, blocks, included.size - bands.size - blocks.size)
    }

    fun uncachedLowerBound(events: List<Event>, days: LongRange, count: (Long) -> Int): Int =
        // A cross-day event can contribute to multiple counts, so summing deficits would overcount.
        days.maxOfOrNull { day -> count(day) - events.count { day in it.firstDay..it.lastDay } }
            ?.coerceAtLeast(0) ?: 0

    private fun timeWindow(events: List<Event>, now: Long, today: Long): Pair<Int, Int> {
        val nowMinute = (now - today * DAY).toInt()
        val bounds = events.map { event ->
            val origin = event.firstDay * DAY
            (event.start - origin).toInt() to (event.end - origin).toInt()
        }
        val span = 660
        val from = (0..(DAY.toInt() - span) step 60).maxWithOrNull(
            compareBy<Int> { start -> bounds.count { (a, b) -> a < start + span && b > start } }
                .thenBy { start -> bounds.sumOf { (a, b) -> (minOf(b, start + span) - maxOf(a, start)).coerceAtLeast(0) } }
                .thenBy { start -> nowMinute in start until start + span }
                .thenBy { start -> -kotlin.math.abs(start - 480) },
        ) ?: 480
        return from to from + span
    }
}
