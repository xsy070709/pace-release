package com.pace.pace

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class CalendarOriginalTest {
    private val marker = "pace://event/" + "a".repeat(32)
    private val before = mapOf("description" to "合成说明", "location" to "", "zone" to "Asia/Shanghai",
        "endZone" to "", "sourceUid" to "source-1", "marker" to "")
    private val args = mapOf("localMarker" to marker, "id" to "57", "previousId" to "57", "before" to before)

    @Test fun acceptsAnOriginalOrAnExactPaceMarker() {
        assertTrue(verifiedCalendarOriginal(args))
        assertTrue(verifiedCalendarOriginal(args + ("before" to (before + mapOf("sourceUid" to "", "marker" to marker)))))
    }

    @Test fun refusesReusedRowsBlankSourcesAndContradictoryMarkers() {
        assertFalse(verifiedCalendarOriginal(args + ("previousId" to "58")))
        assertFalse(verifiedCalendarOriginal(args + ("before" to (before + ("sourceUid" to " ")))))
        assertFalse(verifiedCalendarOriginal(args + ("before" to (before + ("marker" to "pace://event/" + "b".repeat(32))))))
        assertFalse(verifiedCalendarOriginal(args + ("localMarker" to "pace://event/57")))
    }

    @Test fun missingUidRequiresManualReviewAndCannotAuthorizeDeletion() {
        val local = args + ("before" to (before + ("sourceUid" to "")))
        assertFalse(verifiedCalendarOriginal(local, manualUpdate = true))
        val confirmed = local + ("manualOriginalConfirmed" to true)
        assertTrue(verifiedCalendarOriginal(confirmed, manualUpdate = true))
        assertFalse(verifiedCalendarOriginal(confirmed))
        assertFalse(verifiedCalendarOriginal(confirmed + ("previousId" to "99"), manualUpdate = true))
        assertFalse(verifiedCalendarOriginal(confirmed + ("before" to (before + ("marker" to "other"))),
            manualUpdate = true))
    }

    @Test fun requiresFullFieldsForConditionalProviderChanges() {
        for (field in before.keys) {
            assertFalse(verifiedCalendarOriginal(args + ("before" to (before - field))))
        }
        assertFalse(verifiedCalendarOriginal(args + mapOf("id" to "", "previousId" to "")))
    }
}
