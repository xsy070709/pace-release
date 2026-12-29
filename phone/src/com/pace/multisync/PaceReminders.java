package com.pace.multisync;

import android.app.AlarmManager;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.content.BroadcastReceiver;
import android.content.ContentUris;
import android.content.Context;
import android.content.Intent;
import android.database.Cursor;
import android.net.Uri;
import android.provider.CalendarContract.Events;
import org.json.JSONObject;
import java.util.HashSet;
import java.util.ArrayList;
import java.util.Set;

/** Schedules reminders for PACE-created calendar mirrors. */
public class PaceReminders extends BroadcastReceiver {
    private static PendingIntent alarm(Context c, long id) {
        Intent i = new Intent(c, PaceReminders.class).setData(Uri.parse("pace-reminder://" + id));
        return PendingIntent.getBroadcast(c, 0, i, PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
    }

    private static JSONObject metadata(Context c, long calendarId, long id) {
        String raw = c.getSharedPreferences("pace-sync", 0)
                .getString("meta:" + calendarId + ":" + id, null);
        if (raw == null) return new JSONObject();
        try { return new JSONObject(raw); }
        catch (org.json.JSONException e) { return null; }
    }

    private static Long reminderDue(JSONObject meta, long start, long end) {
        if (meta == null || meta.optBoolean("completed", false)) return null;
        Integer minutes = null;
        if (meta.has("reminder_minutes")) {
            if (meta.isNull("reminder_minutes")) return null;
            Object value = meta.opt("reminder_minutes");
            if (!(value instanceof Integer) && !(value instanceof Long)) return null;
            long n = ((Number)value).longValue();
            if (n < 0 || n > 40320) return null;
            minutes = (int)n;
        }
        return ReminderPolicy.due(start, end, minutes);
    }

    public static synchronized void clear(Context c) {
        android.content.SharedPreferences prefs = c.getSharedPreferences("pace_reminders", 0);
        AlarmManager alarms = (AlarmManager)c.getSystemService(Context.ALARM_SERVICE);
        NotificationManager notifications = (NotificationManager)c.getSystemService(Context.NOTIFICATION_SERVICE);
        for (String key : new HashSet<>(prefs.getStringSet("ids", new HashSet<String>()))) {
            long id = Long.parseLong(key);
            alarms.cancel(alarm(c, id));
            notifications.cancel((int)(id ^ (id >>> 32)));
        }
        prefs.edit().clear().apply();
    }

    public static synchronized void refresh(Context c, long calendarId) {
        if (!c.getSystemService(NotificationManager.class).areNotificationsEnabled()) {
            clear(c);
            return;
        }
        AlarmManager alarms = (AlarmManager)c.getSystemService(Context.ALARM_SERVICE);
        NotificationManager notifications = (NotificationManager)c.getSystemService(Context.NOTIFICATION_SERVICE);
        android.content.SharedPreferences prefs = c.getSharedPreferences("pace_reminders", 0);
        int boot = android.provider.Settings.Global.getInt(c.getContentResolver(),
                android.provider.Settings.Global.BOOT_COUNT, -1);
        boolean rebooted = prefs.getInt("boot", boot) != boot;
        Set<String> previous = new HashSet<>(prefs.getStringSet("ids", new HashSet<String>()));
        Set<String> current = new HashSet<>();
        ArrayList<Long> dueNow = new ArrayList<>();
        android.content.SharedPreferences.Editor editor = prefs.edit().putInt("boot", boot);
        String[] columns = {Events._ID, Events.DTSTART, Events.DTEND, Events.HAS_ALARM};
        String where = Events.CALENDAR_ID + "=? AND " + Events.DELETED + "=0 AND " +
                Events.CUSTOM_APP_URI + " LIKE ? AND " + Events.ALL_DAY + "=0";
        try (Cursor cursor = c.getContentResolver().query(Events.CONTENT_URI, columns, where,
                new String[]{Long.toString(calendarId), "pace-wifi-%"}, null)) {
            if (cursor == null) return;
            while (cursor.moveToNext()) {
                long id = cursor.getLong(0), start = cursor.getLong(1), end = cursor.getLong(2);
                String key = Long.toString(id);
                Long target = reminderDue(metadata(c, calendarId, id), start, end);
                if (cursor.getInt(3) != 0 || target == null ||
                        System.currentTimeMillis() > start + ReminderPolicy.LATE_WINDOW) continue;
                long due = target;
                current.add(key);
                long prior = prefs.getLong("due:" + key, Long.MIN_VALUE);
                if (ReminderPolicy.shouldDeliver(System.currentTimeMillis(), start, due,
                        prior == due && prefs.getLong("fired:" + key, Long.MIN_VALUE) == due))
                    dueNow.add(id);
                if (prior != due || rebooted) {
                    alarms.cancel(alarm(c, id));
                    notifications.cancel((int)(id ^ (id >>> 32)));
                    if (prior != due) editor.remove("fired:" + key);
                    if (prior != due || prefs.getLong("fired:" + key, Long.MIN_VALUE) != due)
                        alarms.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP,
                                Math.max(due, System.currentTimeMillis()), alarm(c, id));
                    editor.putLong("due:" + key, due);
                }
            }
        }
        previous.removeAll(current);
        for (String key : previous) {
            long id = Long.parseLong(key);
            alarms.cancel(alarm(c, id));
            notifications.cancel((int)(id ^ (id >>> 32)));
            editor.remove("due:" + key).remove("fired:" + key);
        }
        editor.putStringSet("ids", current).apply();
        for (long id : dueNow)
            deliver(c, new Intent(c, PaceReminders.class).setData(Uri.parse("pace-reminder://" + id)));
    }

    @Override public void onReceive(Context c, Intent intent) {
        synchronized (PaceReminders.class) {
            deliver(c, intent);
        }
    }

    private static void deliver(Context c, Intent intent) {
        if (intent.getData() == null) return;
        long id;
        try { id = Long.parseLong(intent.getData().getHost()); }
        catch (NumberFormatException e) { return; }
        Uri event = ContentUris.withAppendedId(Events.CONTENT_URI, id);
        try {
            String title;
            long start, end, calendarId;
            try (Cursor cursor = c.getContentResolver().query(event,
                new String[]{Events.TITLE, Events.DTSTART, Events.DTEND, Events.HAS_ALARM, Events.CUSTOM_APP_URI, Events.DELETED, Events.CALENDAR_ID},
                null, null, null)) {
            if (cursor == null || !cursor.moveToFirst() || cursor.getInt(3) != 0 || cursor.getInt(5) != 0 ||
                    cursor.getString(4) == null || !cursor.getString(4).startsWith("pace-wifi-")) return;
            title = cursor.getString(0);
            start = cursor.getLong(1);
            end = cursor.getLong(2);
            calendarId = cursor.getLong(6);
            }
            long now = System.currentTimeMillis();
            Long target = reminderDue(metadata(c, calendarId, id), start, end);
            if (target == null || !ReminderPolicy.eligible(now, start, target)) return;
            long due = target;
            NotificationManager manager = (NotificationManager)c.getSystemService(Context.NOTIFICATION_SERVICE);
            if (!manager.areNotificationsEnabled()) return;
            NotificationChannel existing = manager.getNotificationChannel("pace_events");
            if (existing != null && existing.getImportance() == NotificationManager.IMPORTANCE_NONE) return;
            manager.createNotificationChannel(new NotificationChannel("pace_events", "日程提醒", NotificationManager.IMPORTANCE_DEFAULT));
            Intent view = new Intent(Intent.ACTION_VIEW, event);
            PendingIntent open = PendingIntent.getActivity(c, (int)(id ^ (id >>> 32)), view,
                    PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
            Notification.Builder builder = new Notification.Builder(c, "pace_events")
                    .setSmallIcon(android.R.drawable.ic_popup_reminder)
                    .setContentTitle(title)
                    .setContentText(start == end ? "任务即将截止" : "日程即将开始")
                    .setVisibility(Notification.VISIBILITY_PRIVATE).setContentIntent(open).setAutoCancel(true);
            JSONObject meta = metadata(c, calendarId, id);
            String version = c.getSharedPreferences("pace-sync", 0)
                    .getString("delete_version:" + calendarId + ":" + id, "");
            if (meta != null && "task".equals(meta.optString("type")) && !version.isEmpty()) {
                Intent complete = new Intent(c, TaskCompletion.class)
                        .setData(Uri.parse("pace-complete://" + calendarId + "/" + id))
                        .putExtra("calendar", calendarId).putExtra("event", id).putExtra("version", version)
                        .putExtra("title", title).putExtra("start", start).putExtra("end", end);
                PendingIntent action = PendingIntent.getBroadcast(c, 0, complete,
                        PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
                builder.addAction(new Notification.Action.Builder(null, "标为完成", action).build());
            }
            Notification n = builder.build();
            android.content.SharedPreferences prefs = c.getSharedPreferences("pace_reminders", 0);
            String key = Long.toString(id);
            if (prefs.getLong("due:" + key, Long.MIN_VALUE) != due ||
                    prefs.getLong("fired:" + key, Long.MIN_VALUE) == due) return;
            manager.notify((int)(id ^ (id >>> 32)), n);
            prefs.edit().putLong("fired:" + key, due).apply();
        } catch (SecurityException ignored) {
            // Calendar or notification permission was withdrawn.
        }
    }
}
