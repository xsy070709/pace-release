package com.pace.calendarbridge;

import android.content.ContentProviderOperation;
import android.content.ContentResolver;
import android.content.ContentUris;
import android.content.ContentValues;
import android.database.Cursor;
import android.net.Uri;
import android.provider.CalendarContract;
import android.provider.CalendarContract.Attendees;
import android.provider.CalendarContract.Calendars;
import android.provider.CalendarContract.Events;

import java.time.Instant;
import java.time.ZoneOffset;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

final class CalendarGateway {
    private static final String ACCOUNT = "Pace calendar bridge";
    private final ContentResolver resolver;
    private final String packageName;

    CalendarGateway(ContentResolver resolver, String packageName) {
        this.resolver = resolver;
        this.packageName = packageName;
    }

    static final class CalendarChoice {
        final long id;
        final String label;

        CalendarChoice(long id, String label) {
            this.id = id;
            this.label = label;
        }

        @Override
        public String toString() {
            return label + " (#" + id + ")";
        }
    }

    long ensureLocalCalendar(String name, String displayName) {
        String selection = Calendars.ACCOUNT_NAME + "=? AND " + Calendars.ACCOUNT_TYPE
                + "=? AND " + Calendars.NAME + "=?";
        String[] arguments = {ACCOUNT, CalendarContract.ACCOUNT_TYPE_LOCAL, name};
        try (Cursor cursor = resolver.query(Calendars.CONTENT_URI,
                new String[]{Calendars._ID}, selection, arguments, null)) {
            if (cursor != null && cursor.moveToFirst()) {
                return cursor.getLong(0);
            }
        }
        ContentValues values = new ContentValues();
        values.put(Calendars.ACCOUNT_NAME, ACCOUNT);
        values.put(Calendars.ACCOUNT_TYPE, CalendarContract.ACCOUNT_TYPE_LOCAL);
        values.put(Calendars.NAME, name);
        values.put(Calendars.CALENDAR_DISPLAY_NAME, displayName);
        values.put(Calendars.CALENDAR_COLOR, 0xff365a74);
        values.put(Calendars.CALENDAR_ACCESS_LEVEL, Calendars.CAL_ACCESS_OWNER);
        values.put(Calendars.OWNER_ACCOUNT, ACCOUNT);
        values.put(Calendars.VISIBLE, 1);
        values.put(Calendars.SYNC_EVENTS, 1);
        values.put(Calendars.CALENDAR_TIME_ZONE, "Asia/Shanghai");
        Uri uri = Calendars.CONTENT_URI.buildUpon()
                .appendQueryParameter(CalendarContract.CALLER_IS_SYNCADAPTER, "true")
                .appendQueryParameter(Calendars.ACCOUNT_NAME, ACCOUNT)
                .appendQueryParameter(Calendars.ACCOUNT_TYPE, CalendarContract.ACCOUNT_TYPE_LOCAL)
                .build();
        Uri created = resolver.insert(uri, values);
        if (created == null) {
            throw new IllegalStateException("无法创建测试日历");
        }
        return ContentUris.parseId(created);
    }

    List<CalendarChoice> sourceCalendars(long receiverId) {
        List<CalendarChoice> choices = new ArrayList<>();
        try (Cursor cursor = resolver.query(Calendars.CONTENT_URI,
                new String[]{Calendars._ID, Calendars.CALENDAR_DISPLAY_NAME},
                Calendars._ID + "<>? AND " + Calendars.CALENDAR_ACCESS_LEVEL + ">=?",
                new String[]{Long.toString(receiverId), Integer.toString(Calendars.CAL_ACCESS_READ)},
                Calendars.CALENDAR_DISPLAY_NAME + " ASC")) {
            if (cursor != null) {
                while (cursor.moveToNext()) {
                    choices.add(new CalendarChoice(cursor.getLong(0), cursor.getString(1)));
                }
            }
        }
        return choices;
    }

    static final class Snapshot {
        final List<SyncEvent> events = new ArrayList<>();
        int skipped;
    }

    Snapshot snapshot(long calendarId, long receiverId) {
        if (calendarId == receiverId) {
            throw new IllegalArgumentException("来源和接收日历必须不同");
        }
        Snapshot snapshot = new Snapshot();
        String[] columns = {Events._ID, Events.TITLE, Events.ALL_DAY, Events.DTSTART,
                Events.DTEND, Events.RRULE, Events.RDATE, Events.EXDATE,
                Events.ORIGINAL_ID, Events.ORIGINAL_SYNC_ID, Events.STATUS,
                Events.EXRULE, Events.ORGANIZER};
        try (Cursor cursor = resolver.query(Events.CONTENT_URI, columns,
                Events.CALENDAR_ID + "=? AND " + Events.DELETED + "=0",
                new String[]{Long.toString(calendarId)}, Events._ID + " ASC")) {
            if (cursor == null) {
                throw new IllegalStateException("无法读取来源日历");
            }
            while (cursor.moveToNext()) {
                long id = cursor.getLong(0);
                if (hasText(cursor, 5) || hasText(cursor, 6) || hasText(cursor, 7)
                        || (!cursor.isNull(8) && cursor.getLong(8) > 0) || hasText(cursor, 9)
                        || cursor.getInt(10) == Events.STATUS_CANCELED || hasText(cursor, 11)
                        || hasAttendees(id, cursor.getString(12))) {
                    snapshot.skipped++;
                    continue;
                }
                if (cursor.isNull(3) || cursor.isNull(4)) {
                    snapshot.skipped++;
                    continue;
                }
                boolean allDay = cursor.getInt(2) != 0;
                Instant start = Instant.ofEpochMilli(cursor.getLong(3));
                Instant end = Instant.ofEpochMilli(cursor.getLong(4));
                String startValue = start.toString();
                String endValue = end.toString();
                if (allDay) {
                    startValue = start.atZone(ZoneOffset.UTC).toLocalDate().toString();
                    endValue = end.atZone(ZoneOffset.UTC).toLocalDate().toString();
                }
                snapshot.events.add(new SyncEvent(Long.toString(id),
                        cursor.isNull(1) ? "" : cursor.getString(1), allDay, startValue, endValue));
            }
        }
        return snapshot;
    }

    private static boolean hasText(Cursor cursor, int index) {
        return !cursor.isNull(index) && !cursor.getString(index).isEmpty();
    }

    private boolean hasAttendees(long eventId, String organizer) {
        try (Cursor cursor = resolver.query(Attendees.CONTENT_URI,
                new String[]{Attendees.ATTENDEE_EMAIL, Attendees.ATTENDEE_RELATIONSHIP},
                Attendees.EVENT_ID + "=?",
                new String[]{Long.toString(eventId)}, null)) {
            if (cursor == null) {
                throw new IllegalStateException("无法读取日程参会信息");
            }
            while (cursor.moveToNext()) {
                String email = cursor.getString(0);
                if (cursor.getInt(1) == Attendees.RELATIONSHIP_ORGANIZER
                        || (organizer != null && organizer.equalsIgnoreCase(email))) {
                    continue;
                }
                return true;
            }
            return false;
        }
    }

    int applyReceived(long receiverId, List<SyncEvent> events) throws Exception {
        Map<String, ExistingEvent> existing = new HashMap<>();
        String[] columns = {Events._ID, Events.CUSTOM_APP_URI, Events.TITLE,
                Events.ALL_DAY, Events.DTSTART, Events.DTEND};
        try (Cursor cursor = resolver.query(Events.CONTENT_URI, columns,
                Events.CALENDAR_ID + "=? AND " + Events.CUSTOM_APP_PACKAGE + "=? AND "
                        + Events.DELETED + "=0",
                new String[]{Long.toString(receiverId), packageName}, null)) {
            if (cursor == null) {
                throw new IllegalStateException("无法读取接收日历");
            }
            while (cursor.moveToNext()) {
                String marker = cursor.getString(1);
                if (marker != null && existing.put(marker, new ExistingEvent(cursor)) != null) {
                    throw new IllegalStateException("接收日历中存在重复同步标识");
                }
            }
        }
        ArrayList<ContentProviderOperation> operations = new ArrayList<>();
        for (SyncEvent event : events) {
            String marker = new Uri.Builder().scheme("pace").authority("events")
                    .appendPath(event.id).build().toString();
            ExistingEvent old = existing.get(marker);
            if (old != null && old.matches(event)) {
                continue;
            }
            ContentValues values = new ContentValues();
            values.put(Events.CALENDAR_ID, receiverId);
            values.put(Events.TITLE, event.title);
            values.put(Events.ALL_DAY, event.allDay ? 1 : 0);
            values.put(Events.DTSTART, event.startMillis);
            values.put(Events.DTEND, event.endMillis);
            values.put(Events.EVENT_TIMEZONE, "UTC");
            values.put(Events.CUSTOM_APP_PACKAGE, packageName);
            values.put(Events.CUSTOM_APP_URI, marker);
            values.putNull(Events.RRULE);
            values.putNull(Events.RDATE);
            values.putNull(Events.EXDATE);
            values.putNull(Events.DURATION);
            ContentProviderOperation.Builder operation;
            if (old == null) {
                operation = ContentProviderOperation.newInsert(Events.CONTENT_URI);
            } else {
                operation = ContentProviderOperation.newUpdate(
                        ContentUris.withAppendedId(Events.CONTENT_URI, old.id)).withExpectedCount(1);
            }
            operations.add(operation.withValues(values).build());
        }
        if (!operations.isEmpty()) {
            resolver.applyBatch(CalendarContract.AUTHORITY, operations);
        }
        return operations.size();
    }

    private static final class ExistingEvent {
        final long id;
        final String title;
        final boolean allDay;
        final long start;
        final long end;

        ExistingEvent(Cursor cursor) {
            id = cursor.getLong(0);
            title = cursor.getString(2);
            allDay = cursor.getInt(3) != 0;
            start = cursor.getLong(4);
            end = cursor.getLong(5);
        }

        boolean matches(SyncEvent event) {
            return event.title.equals(title) && event.allDay == allDay
                    && event.startMillis == start && event.endMillis == end;
        }
    }
}
