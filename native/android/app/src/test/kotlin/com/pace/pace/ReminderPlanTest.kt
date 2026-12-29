package com.pace.pace

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.time.temporal.ChronoUnit
import java.util.TimeZone

class ReminderPlanTest {
    private val beijing = TimeZone.getTimeZone("Asia/Shanghai")
    private val epoch = LocalDate.of(2026, 11, 30)
    private val start = Instant.parse("2027-01-08T07:00:00Z").toEpochMilli()
    private fun minute(day: String, m: Int) = ChronoUnit.DAYS.between(epoch, LocalDate.parse(day))*1440+m
    private fun task(id: Int = 1, lead: Int = 90) = JSONObject()
        .put("id", id).put("rem", lead).put("task", true).put("due", minute("2027-01-08", 900)).put("t","交报告")
    private fun calendar(vararg rows: JSONObject) = JSONObject().put("data", JSONArray(rows.toList()))
    private fun plan(file: JSONObject, now: Long = start - 8*86_400_000L, fired: Set<String> = emptySet()) =
        ReminderPlanner.plan(file, beijing, now, fired)

    @Test fun permissionIndependentPlanUsesCivilEpochAndRealMinutes() {
        for (lead in listOf(1, 15, 30, 60, 90, 1440, 10080, 40320)) {
            val file = calendar(task(lead = lead))
            val at = start - lead*60_000L
            assertEquals(at, plan(file, at - 1).next)
            val active = plan(file, at)
            assertNull(active.next)
            assertEquals("t1", active.due.single().slot)
            assertEquals(start, active.due.single().target)
        }
    }

    @Test fun editingMovingCompletingDeletingAndRestoringRebuildTheNextAlarm() {
        val row = task()
        val file = calendar(row)
        val old = plan(file).next!!
        row.put("rem", 1440)
        assertEquals(start - 86_400_000L, plan(file).next)
        row.put("due", row.getLong("due")+2*1440)
        assertTrue(plan(file, old).due.isEmpty())
        assertEquals(start+86_400_000L, plan(file, old).next)
        row.put("done", true)
        assertTrue(plan(file).keep.isEmpty())
        row.put("done", false)
        assertEquals(start+86_400_000L, plan(file).next)
        row.put("rem", 0)
        assertNull(plan(file).next)
        assertTrue(plan(calendar(), old).keep.isEmpty())
    }

    @Test fun completedOrDeletedItemCannotFireWhenAnOldBroadcastArrives() {
        val row = task()
        val file = calendar(row)
        val at = plan(file).next!!
        assertTrue(plan(calendar(),at).due.isEmpty())
        row.put("done",true)
        assertTrue(plan(file, at).due.isEmpty())
        row.put("done",false).put("rem",0)
        assertTrue(plan(file, at).due.isEmpty())
    }

    @Test fun restartAndDuplicateBroadcastsDoNotRefireTheSamePoint() {
        val file = calendar(task(), task(2), task(3,15))
        val now = plan(file).next!!
        val active = plan(file, now)
        assertEquals(2, active.due.size)
        val fired = active.due.map { it.key }.toSet()
        val restart = plan(JSONObject(file.toString()), now+1, fired)
        assertTrue(restart.due.isEmpty())
        assertEquals(start-900000L, restart.next)
        assertEquals(1,restart.pending)
        assertEquals(1,plan(file,start+300000L,fired).due.size)
        assertTrue(plan(file,start+300001L,fired).keep.isEmpty())
        assertTrue(plan(file,start+300001L,fired).history.isEmpty())
    }

    @Test fun renameRetainsTheFiredKeyButUsesTheLatestTitleForEachSlot() {
        val row = task().put("d", minute("2027-01-08",0)/1440).put("s",870).put("e",900)
        val file = calendar(row)
        val now = start - 60*60_000L
        val keys = plan(file, now).due.map { it.key }.toSet()
        assertEquals(2, keys.size)
        row.put("t","  交修订稿  ")
        val refreshed = plan(file, now, keys)
        assertEquals(keys, refreshed.keep)
        assertEquals(keys, refreshed.history)
        assertTrue(refreshed.due.isEmpty())
        assertEquals(setOf("交修订稿"), refreshed.titles.values.toSet())
        row.put("done", true)
        assertTrue(plan(file, now, keys).titles.isEmpty())
    }

    @Test fun plannedTaskHasIndependentStartAndDeadlineButCoincidentTargetsAlertOnce() {
        val row = task().put("d", minute("2027-01-08",0)/1440).put("s",840).put("e",1500)
        assertEquals(2,plan(calendar(row)).pending)
        assertEquals(start-150*60_000L,plan(calendar(row)).next)
        row.put("s",900)
        assertEquals(1,plan(calendar(row)).pending)
        row.put("all_day",true)
        assertEquals(1,plan(calendar(row)).pending)
        row.put("due",0)
        assertNull(plan(calendar(row)).next)
    }

    @Test fun malformedDisabledDuplicateAndSampleRowsDoNotLeakIntoThePlan() {
        val rows = listOf(task(1), task(1), task(2,-1), task(3,40321), task(4,0),
            task(5).put("rem", 2.1),task(6).put("done","false"),task(7).put("id",0),
            task(8).put("due",Long.MAX_VALUE),task(9).put("task",false).put("d",1).put("s",1440))
        val result = plan(calendar(*rows.toTypedArray()))
        assertTrue(result.keep.isEmpty())
        assertTrue(result.skipped>0)
        val sample = calendar(task()).put("sample",true)
        assertNull(plan(sample).next)
        sample.put("alternate",calendar(task(99)))
        assertEquals("t99",plan(sample,start).due.single().slot)
    }

    @Test fun timezoneChangeAndBothDstBoundariesRespectLocalClock() {
        val ny=TimeZone.getTimeZone("America/New_York")
        val fold=minute("2026-11-01",90)
        val early=Instant.parse("2026-11-01T05:30:00Z").toEpochMilli()
        val late=early+3600000L
        assertNull(ReminderPlanner.instant(fold,ny))
        assertEquals(early,ReminderPlanner.instant(fold,ny,early))
        assertEquals(late,ReminderPlanner.instant(fold,ny,late))
        assertNull(ReminderPlanner.instant(minute("2026-03-08",150),ny))
        for (name in listOf("America/New_York","Asia/Shanghai","Australia/Lord_Howe","Europe/Paris")) {
            val zone=ZoneId.of(name)
            for(day in 0..364) {
                val local = LocalDate.of(2027,1,1).plusDays(day.toLong()).atTime(14,20)
                val expected = local.atZone(zone).toInstant().toEpochMilli()
                assertEquals(expected,ReminderPlanner.instant(minute(local.toLocalDate().toString(),860),
                    TimeZone.getTimeZone(name)))
            }
        }
    }

    @Test fun providerOriginalResolvesFallBackOnlyForItsOwnLinkedEvent() {
        val ny=TimeZone.getTimeZone("America/New_York")
        val start=Instant.parse("2026-11-01T06:30:00Z").toEpochMilli()
        val item=task().put("task",false).put("device_uid","local")
            .put("d",minute("2026-11-01",0)/1440).put("s",90).put("e",155)
        val root=calendar(item)
        val source=JSONObject().put("local",JSONObject().put("base",JSONObject().put("start",start)))
        fun next()=ReminderPlanner.plan(root,ny,start-86_400_000L,emptySet()).next
        assertNull(next())
        root.put("deviceCalendars",JSONObject().put("a",source))
        assertEquals(start-90*60_000L,next())
        root.getJSONObject("deviceCalendars").put("b",source)
        assertNull(next())
    }
}
