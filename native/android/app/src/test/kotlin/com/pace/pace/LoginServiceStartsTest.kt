package com.pace.pace

import org.junit.Assert.*
import org.junit.Test

class LoginServiceStartsTest {
    private val calls = mutableListOf<String>()
    private val queue = mutableListOf<() -> Unit>()
    private var lost = 0
    private val starts = LoginServiceStarts(
        { calls.add("foreground") }, { calls.add("release $it") }, { queue.add(it) }
    )

    private fun session() = LoginSession({}, {}, { lost++ })
    private fun flush() {
        while (queue.isNotEmpty()) queue.removeAt(0)()
    }

    @Test fun cancelledAndExpiredStartsPromoteBeforeLookupAndRelease() {
        for (id in 1..2) {
            var entry: LoginSession? = null
            val attempt = LoginSession({}, { entry = null }, { fail() })
            entry = attempt
            if (id == 1) attempt.close() else assertFalse(attempt.awaitStart(1))
            starts.deliver(id) { calls.add("lookup"); entry }
            assertEquals(listOf("foreground", "lookup", "release $id"), calls)
            calls.clear()
            assertFalse(attempt.started { fail() })
        }
    }

    @Test fun cancellationBetweenLookupAndReadyDoesNotLeaveANotice() {
        val expired = session()
        starts.deliver(1) { expired.also { it.close() } }
        assertEquals(listOf("foreground", "release 1"), calls)
        assertEquals(0, lost)
    }

    @Test fun delayedStopAndStaleStartCannotKillANewerSession() {
        val old = session()
        starts.deliver(1) { old }
        old.close()
        val next = session()
        starts.deliver(2) { next }
        flush()
        starts.deliver(3) { null }
        starts.timeout(1)
        assertEquals(List(3) { "foreground" }, calls)
        assertTrue(next.awaitStart(1))
        next.close()
        flush()
        assertEquals("release 3", calls.last())
        assertEquals(4, calls.size)
        assertEquals(0, lost)
    }

    @Test fun timeoutAndDestroyDoNotDoubleRelease() {
        val active = session()
        starts.deliver(10) { active }
        starts.timeout(10)
        starts.destroy()
        flush()
        assertEquals(listOf("foreground", "release 10"), calls)
        assertEquals(1, lost)
        assertFalse(active.awaitStart(1))
    }

    @Test fun failedPromotionDoesNotSignalReadyOrStartABrowser() {
        val blocked = LoginServiceStarts({ error("blocked") }, { calls.add("release $it") }, { fail() })
        val attempt = session()
        blocked.deliver(11) { attempt }
        assertFalse(attempt.awaitStart(1))
        assertEquals(listOf("release 11"), calls)
        assertEquals(1, lost)
    }
}
