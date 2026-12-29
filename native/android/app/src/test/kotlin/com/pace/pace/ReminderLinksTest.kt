package com.pace.pace

import org.junit.Assert.*
import org.junit.Test

class ReminderLinksTest {
    private val first = ReminderPoint("t11", "private-title", 1_800_000_000_000L, 90, 100)
    private val second = first.copy(slot = "e12")

    @Test fun distinctOpaqueActionsSurviveReopeningAndCannotBeReplayed() {
        val links = ReminderLinks(emptySet())
        val a = links.issue(first)
        val b = links.issue(second)
        assertNotEquals(a, b)
        assertFalse(a.contains(first.title))
        assertFalse(a.contains(first.key))
        val reopened = ReminderLinks(links.snapshot())
        assertTrue(reopened.hasPending(second.key))
        assertNull(reopened.consume(links.issue(first.copy(slot = "t13"))))
        assertEquals(second.key, reopened.consume(b))
        assertFalse(reopened.hasPending(second.key))
        assertTrue(reopened.hasPending(first.key))
        assertNull(reopened.consume(b))
        val again = ReminderLinks(reopened.snapshot())
        assertNull(again.consume(b))
        assertEquals(first.key, again.consume(a))
        assertTrue(again.snapshot().isEmpty())
    }

    @Test fun replacingOrRemovingAnAlertInvalidatesItsActionOnly() {
        val links = ReminderLinks(emptySet())
        val a = links.issue(first)
        val b = links.issue(second)
        val replacement = links.issue(first)
        assertNull(links.consume(a))
        links.retain(setOf(second.key))
        assertNull(links.consume(replacement))
        assertEquals(second.key, links.consume(b))
        val c = links.issue(first)
        links.retain(emptySet())
        assertNull(links.consume(c))
    }

    @Test fun coldLaunchAndSubsequentTapsKeepDistinctTargetsInOrder() {
        val queue = ReminderOpens()
        val links = ReminderLinks(emptySet())
        val a = links.issue(first)
        val b = links.issue(second)
        for (s in listOf(null, "", "android.intent.action.MAIN", first.key, "t11", "$a.bad")) {
            assertFalse(queue.add(s))
        }
        assertTrue(queue.add(a))
        assertFalse(queue.add(a))
        assertTrue(queue.add(b))
        assertEquals(a, queue.next())
        assertEquals(b, queue.next())
        assertNull(queue.next())
    }

    @Test fun ambiguousOrMalformedStoredActionsNeverOpenAnItem() {
        val a = ReminderLinks(emptySet()).issue(first)
        assertNull(ReminderLinks(setOf(a)).consume(a))
        assertNull(ReminderLinks(setOf("$a|")).consume(a))
        assertNull(ReminderLinks(setOf("$a|${first.key}", "$a|${second.key}")).consume(a))
        assertNull(ReminderLinks(setOf("t11|${first.key}")).consume("t11"))
    }

    @Test fun scopeChangesOnAccountOrWholeWorkspaceReplacementOnly() {
        val local = org.json.JSONObject()
        val original = ReminderWorkspace(local)
        assertTrue(original.scope.isEmpty())
        val binding = org.json.JSONObject().put("origin", "https://pace.invalid").put("username", "tester")
        local.put("cloud", binding)
        val current = ReminderWorkspace(local).scope
        assertFalse(current.single().contains("tester"))
        binding.put("revision", 4).put("base", "modified")
        assertEquals(current, ReminderWorkspace(local).scope)
        binding.put("username", "other")
        assertNotEquals(current, ReminderWorkspace(local).scope)
        val other = ReminderWorkspace(local).scope
        local.put("reminderGeneration", "1".repeat(32))
        assertNotEquals(other, ReminderWorkspace(local).scope)
        val sample = org.json.JSONObject().put("sample", true).put("alternate", local)
        assertEquals(ReminderWorkspace(local).scope, ReminderWorkspace(sample).scope)
        for (bad in listOf("wrong", "", 1, "A".repeat(32))) {
            local.put("reminderGeneration", bad)
            assertTrue(runCatching { ReminderWorkspace(local) }.isFailure)
        }
    }
}
