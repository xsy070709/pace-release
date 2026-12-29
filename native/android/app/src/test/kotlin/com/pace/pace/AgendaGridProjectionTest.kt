package com.pace.pace

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class AgendaGridProjectionTest {
    private val day = 29L
    private val midnight = day * AgendaGridProjection.DAY
    private val now = midnight + 10 * 60

    @Test
    fun `large starts yesterday medium starts today and high font scale reflows`() {
        assertEquals(7, AgendaGridProjection.columns(370, 430, 1f))
        assertEquals(3, AgendaGridProjection.columns(370, 172, 1f))
        assertEquals(1, AgendaGridProjection.columns(210, 140, 1f))
        assertEquals(0, AgendaGridProjection.columns(180, 200, 1f))
        assertEquals(0, AgendaGridProjection.columns(110, 86, 1f))
        assertEquals(3, AgendaGridProjection.columns(370, 430, 2f))
        assertEquals(day - 1, grid(emptyList(), columns = 7).firstDay)
        assertEquals(day, grid(emptyList(), columns = 3).firstDay)
    }

    @Test
    fun `overlap uses parallel lanes while a later interval recovers the whole column`() {
        val first = event(1, 570, 660)
        val second = event(2, 570, 630)
        val later = event(3, 660, 720)
        val projected = grid(listOf(second, later, first)).blocks
        assertEquals(listOf(1L, 2L, 3L), projected.map { it.event.id })
        assertEquals(listOf(0, 1, 0), projected.map { it.lane })
        assertEquals(listOf(2, 2, 1), projected.map { it.lanes })
        assertEquals(listOf(90, 60, 60), projected.map { it.until - it.from })
    }

    @Test
    fun `civil midnight uses exclusive ends and a multi day band uses adjacent columns`() {
        val endsAtMidnight = event(1, 22 * 60, 1440)
        val continuesAfterMidnight = event(2, -120, 60)
        val allDay = event(3, 0, 2880, allDay = true)
        val result = grid(listOf(allDay, continuesAfterMidnight, endsAtMidnight), columns = 7)
        assertEquals(listOf(2L, 3L), result.bands.map { it.event.id })
        assertEquals(listOf(0, 1), result.bands.map { it.firstColumn })
        assertEquals(listOf(1, 2), result.bands.map { it.lastColumn })
        assertEquals(listOf(0, 1), result.bands.map { it.row })
        assertEquals(endsAtMidnight.id, result.blocks.single().event.id)
    }

    @Test
    fun `dense lanes and clipped ranges expose unique omissions`() {
        val events = listOf(event(1, 500, 630), event(2, 500, 620), event(3, 500, 610),
            event(4, 1300, 1400), event(5, 520, 540), event(6, 0, 50))
        val result = grid(events)
        assertEquals(listOf(6L, 1L, 2L), result.blocks.map { it.event.id })
        assertEquals(3, result.omitted)
        assertTrue(result.blocks.all { it.from >= result.from && it.until <= result.until })
        assertEquals(2, AgendaGridProjection.uncachedLowerBound(listOf(event(9, 0, 2880, allDay = true)),
            day..day + 1) { 3 })
    }

    @Test
    fun `an all day event that began before the viewport still appears`() {
        val alreadyStarted = event(1, -3 * 1440, 1440, allDay = true)
        val result = grid(listOf(alreadyStarted), columns = 7)
        assertEquals(0, result.omitted)
        assertEquals(0, result.bands.single().firstColumn)
        assertEquals(1, result.bands.single().lastColumn)
    }

    @Test
    fun `previous day placement stays on the left when now passes midnight`() {
        val yesterday = event(1, -840, -780)
        val today = event(2, 600, 660)
        val before = grid(listOf(yesterday, today), columns = 7, at = midnight - 1)
        val after = grid(listOf(yesterday, today), columns = 7, at = midnight)
        assertEquals(listOf(1, 2), before.blocks.map { it.column })
        assertEquals(listOf(0, 1), after.blocks.map { it.column })
    }

    private fun event(id: Long, from: Int, until: Int, allDay: Boolean = false) =
        AgendaGridProjection.Event(id, midnight + from, midnight + until, allDay, "示例 $id")

    private fun grid(events: List<AgendaGridProjection.Event>, columns: Int = 1, at: Long = now) =
        AgendaGridProjection.project(events, at, columns, bandRows = 2, laneLimit = 2)
}
