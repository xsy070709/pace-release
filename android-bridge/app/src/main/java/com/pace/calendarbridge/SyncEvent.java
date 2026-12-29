package com.pace.calendarbridge;

import org.json.JSONException;
import org.json.JSONObject;

import java.time.Instant;
import java.time.LocalDate;
import java.time.ZoneOffset;
import java.time.format.DateTimeParseException;

final class SyncEvent {
    final String id;
    final String title;
    final boolean allDay;
    final String start;
    final String end;
    final long startMillis;
    final long endMillis;

    SyncEvent(String id, String title, boolean allDay, String start, String end) {
        if (id.trim().isEmpty()) {
            throw new IllegalArgumentException("日程缺少标识");
        }
        this.id = id;
        this.title = title;
        this.allDay = allDay;
        try {
            if (allDay) {
                LocalDate startDate = LocalDate.parse(start);
                LocalDate endDate = LocalDate.parse(end);
                this.start = startDate.toString();
                this.end = endDate.toString();
                startMillis = startDate.atStartOfDay(ZoneOffset.UTC).toInstant().toEpochMilli();
                endMillis = endDate.atStartOfDay(ZoneOffset.UTC).toInstant().toEpochMilli();
            } else {
                if (!start.endsWith("Z") || !end.endsWith("Z")) {
                    throw new IllegalArgumentException("定时日程需要 UTC 时间");
                }
                Instant startTime = Instant.parse(start);
                Instant endTime = Instant.parse(end);
                this.start = startTime.toString();
                this.end = endTime.toString();
                startMillis = startTime.toEpochMilli();
                endMillis = endTime.toEpochMilli();
            }
        } catch (DateTimeParseException | ArithmeticException exception) {
            throw new IllegalArgumentException("日程日期无效", exception);
        }
        if (endMillis < startMillis || (allDay && endMillis == startMillis)) {
            throw new IllegalArgumentException("日程起止时间无效");
        }
    }

    static SyncEvent fromJson(JSONObject json) throws JSONException {
        Object allDay = json.get("all_day");
        if (!(allDay instanceof Boolean)) {
            throw new IllegalArgumentException("全天标记无效");
        }
        return new SyncEvent(string(json, "id"), string(json, "title"),
                (Boolean) allDay, string(json, "start"), string(json, "end"));
    }

    private static String string(JSONObject json, String name) throws JSONException {
        Object value = json.get(name);
        if (!(value instanceof String)) {
            throw new IllegalArgumentException("日程字段类型无效");
        }
        return (String) value;
    }

    JSONObject toJson() throws JSONException {
        return new JSONObject().put("id", id).put("title", title).put("all_day", allDay)
                .put("start", start).put("end", end);
    }
}
