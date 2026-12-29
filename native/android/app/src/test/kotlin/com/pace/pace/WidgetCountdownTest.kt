package com.pace.pace

import org.junit.Assert.assertEquals
import org.junit.Test

class WidgetCountdownTest {
    @Test
    fun ordersTodayThenFutureThenMostRecentPastWithStableIds() {
        val entries = listOf(
            WidgetCountdown(8, 12, "B"),
            WidgetCountdown(2, 9, "Yesterday"),
            WidgetCountdown(4, 5, "Older"),
            WidgetCountdown(7, 12, "A"),
            WidgetCountdown(5, 10, "Today"),
            WidgetCountdown(3, 9, "Also yesterday"),
        )
        assertEquals(listOf(5L, 7L, 8L, 2L, 3L, 4L),
            WidgetCountdown.ordered(entries, 10).map { it.id })
        assertEquals(listOf(7L, 8L, 5L, 2L, 3L, 4L),
            WidgetCountdown.ordered(entries, 12).map { it.id })
        assertEquals(emptyList<WidgetCountdown>(), WidgetCountdown.ordered(emptyList(), 12))
    }

    @Test
    fun labelsAndStylesUseCivilDayDifferences() {
        assertEquals("已过 1 天", WidgetCountdown.label(-1))
        assertEquals("就是今天", WidgetCountdown.label(0))
        assertEquals("1 天后", WidgetCountdown.label(1))
        assertEquals(
            listOf(CountdownProximity.PAST, CountdownProximity.TODAY,
                CountdownProximity.SOON, CountdownProximity.SOON,
                CountdownProximity.WEEK, CountdownProximity.WEEK, CountdownProximity.LATER),
            listOf(-1L, 0L, 1L, 2L, 3L, 7L, 8L).map { CountdownProximity.forDistance(it) },
        )
    }
}
