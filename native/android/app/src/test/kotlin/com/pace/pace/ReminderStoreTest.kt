package com.pace.pace

import java.io.File
import org.junit.Assert.*
import org.junit.Test

class ReminderStoreTest {
    private val files = File("files")

    @Test fun normalBuildUsesTheOriginalFile() {
        assertEquals(File(files, "pace-v1.json"), reminderStore(files, "primary"))
    }

    @Test fun loopbackBuildsReadExactlyTheirOwnFlutterStoreEvenWhenItIsAbsent() {
        for (profile in listOf("demo", "QA_android-2")) {
            val folder = "cloud-test-$profile"
            val actual = reminderStore(files, folder)
            assertEquals(File(File(files, folder), "pace-v1.json"), actual)
            assertNotEquals(reminderStore(files, "primary"), actual)
        }
    }

    @Test fun missingOrInvalidBuildMetadataCannotFallBackToPersonalData() {
        for (name in listOf(null, "", "demo", "cloud-test-", "cloud-test-../a",
            "cloud-test-a/b", "cloud-test-a\\b", "cloud-test-a.b", "cloud-test-a\n")) {
            assertThrows(IllegalArgumentException::class.java) { reminderStore(files, name) }
        }
    }
}
