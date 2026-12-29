package com.pace.calendarbridge;

import org.json.JSONArray;
import org.json.JSONObject;
import org.junit.Test;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertThrows;

public final class SyncProtocolTest {
    private JSONObject timed(String id) throws Exception {
        return new JSONObject().put("id", id).put("title", "")
                .put("all_day", false).put("start", "2026-11-26T01:00:00Z")
                .put("end", "2026-11-26T01:00:00Z");
    }

    private String response(JSONArray events) throws Exception {
        return new JSONObject().put("events", events).put("outlook_updated", 0).toString();
    }

    @Test
    public void acceptsUntitledInstantEvent() throws Exception {
        SyncEvent event = SyncEvent.fromJson(timed("event-1"));
        assertEquals("", event.title);
        assertEquals(event.startMillis, event.endMillis);
    }

    @Test
    public void allDayPreservesExclusiveUtcDateBoundary() {
        SyncEvent event = new SyncEvent("all-day", "全天", true, "2026-11-26", "2026-11-27");
        assertEquals(1795651200000L, event.startMillis);
        assertEquals(86400000L, event.endMillis - event.startMillis);
        assertEquals("2026-11-27", event.end);
    }

    @Test
    public void rejectsEmptyAllDayRange() {
        assertThrows(IllegalArgumentException.class, () ->
                new SyncEvent("all-day", "", true, "2026-11-26", "2026-11-26"));
    }

    @Test
    public void rejectsWrongBooleanType() throws Exception {
        JSONObject event = timed("event-1").put("all_day", "false");
        assertThrows(IllegalArgumentException.class, () -> SyncEvent.fromJson(event));
    }

    @Test
    public void rejectsDuplicateResponseIdentifiers() throws Exception {
        String body = response(new JSONArray().put(timed("same")).put(timed("same")));
        assertThrows(IllegalArgumentException.class, () -> SyncClient.parseResponse(body));
    }

    @Test
    public void rejectsResponseWithLaterInvalidEvent() throws Exception {
        JSONObject invalid = timed("bad").put("end", "2026-11-26T00:59:00Z");
        String body = response(new JSONArray().put(timed("valid")).put(invalid));
        assertThrows(IllegalArgumentException.class, () -> SyncClient.parseResponse(body));
    }
}
