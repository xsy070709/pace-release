package com.pace.pace

import org.junit.Assert.*
import org.junit.Test
import java.time.LocalDate
import java.time.ZoneOffset

class DeviceEventDatesTest {
    @Test fun androidUtcMidnightBecomesAnExclusiveCivilInterval() {
        for (year in 2024..2031) {
            val first = LocalDate.of(year, 1, 1)
            for (n in 0 until first.lengthOfYear()) {
                val day = first.plusDays(n.toLong())
                for (duration in listOf(1L, 3L, 7L)) {
                    val stop = day.plusDays(duration)
                    val pair = DeviceEventDates(true, day.atStartOfDay().toInstant(ZoneOffset.UTC).toEpochMilli(),
                        stop.atStartOfDay().toInstant(ZoneOffset.UTC).toEpochMilli())
                    val wire = pair.wire()
                    assertEquals(mapOf("allDay" to true, "start" to day.toString(), "end" to stop.toString()), wire)
                    assertEquals(pair, DeviceEventDates.parse(wire))
                }
            }
        }
    }

    @Test fun overnightAndPreEpochInstantsDoNotLosePrecision() {
        for (start in listOf(-1800000L, 0L, 1798759800000L)) {
            val dates = DeviceEventDates(false, start, start + 3_600_000)
            assertEquals(dates, DeviceEventDates.parse(dates.wire()))
            assertEquals(start, dates.wire()["start"])
        }
        assertEquals(DeviceEventDates(false, 0, 900000),
            DeviceEventDates.parse(mapOf("start" to 0, "end" to 900000)))
    }

    @Test fun secondsAtEitherBoundaryAreNotSilentlyTruncated() {
        assertThrows(IllegalArgumentException::class.java) { DeviceEventDates(false, 31_000, 3_600_000) }
        assertThrows(IllegalArgumentException::class.java) { DeviceEventDates(false, 0, 3_631_000) }
        assertThrows(IllegalArgumentException::class.java) { DeviceEventDates(false, 0, 3_600_001) }
    }

    @Test fun invalidOrMixedBoundariesAreNotRounded() {
        val valid = mapOf("allDay" to true, "start" to "2028-02-29", "end" to "2028-03-01")
        for (bad in listOf(valid + ("start" to "2027-02-29"), valid + ("start" to "2028-03-01"),
            valid + ("end" to 0), valid + ("allDay" to 1), mapOf("start" to 0.5, "end" to 900000))) {
            assertThrows(IllegalArgumentException::class.java) { DeviceEventDates.parse(bad) }
        }
        assertThrows(IllegalArgumentException::class.java) { DeviceEventDates(true, 1, 86_400_000) }
        assertThrows(IllegalArgumentException::class.java) { DeviceEventDates(false, 0, 840_000) }
    }
}
