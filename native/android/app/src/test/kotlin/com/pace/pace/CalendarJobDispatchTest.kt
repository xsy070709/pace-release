package com.pace.pace

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

class CalendarJobDispatchTest {
    @Test fun coldJobWaitsForWorkspaceRestoreAndDispatchesOnce() {
        val dispatch = CalendarJobDispatch<Any>()
        val cold = Any()
        assertTrue(dispatch.begin(cold))
        assertNull(dispatch.takeReady())
        dispatch.workspaceReady()
        assertSame(cold, dispatch.takeReady())
        assertNull(dispatch.takeReady())
        assertTrue(dispatch.complete(cold))
    }

    @Test fun lateReplyCannotFinishAReplacementJob() {
        val dispatch = CalendarJobDispatch<Any>()
        dispatch.workspaceReady()
        val first = Any()
        val replacement = Any()
        assertTrue(dispatch.begin(first))
        assertSame(first, dispatch.takeReady())
        assertFalse(dispatch.begin(replacement))
        assertTrue(dispatch.complete(first))
        assertTrue(dispatch.begin(replacement))
        assertFalse(dispatch.complete(first))
        assertEquals(replacement, dispatch.takeReady())
    }
}
