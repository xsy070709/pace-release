package com.pace.multisync;

import android.content.BroadcastReceiver;
import android.content.ContentUris;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.database.Cursor;
import android.provider.CalendarContract.Events;
import org.json.JSONObject;
import java.security.MessageDigest;
import java.util.Locale;

public class TaskCompletion extends BroadcastReceiver {
    /** Queues completion only if the user-confirmed version still matches the mirror. */
    public static boolean request(Context c, long calendarId, long eventId, String expectedVersion) {
        SharedPreferences settings = SyncService.settings(c);
        if (!settings.getBoolean("on", false) || !"wifi".equals(settings.getString("mode", ""))
                || !Long.toString(calendarId).equals(settings.getString("ids", "").split(",", 2)[0]))
            return false;
        String key = calendarId + ":" + eventId;
        SharedPreferences prefs = c.getSharedPreferences("pace-sync", 0);
        String uid = prefs.getString("uid:" + key, "");
        String version = prefs.getString("delete_version:" + key, "");
        if (expectedVersion == null || expectedVersion.isEmpty() || !expectedVersion.equals(version) || uid.isEmpty()) return false;
        try {
            if (!Mirror.identity(c.getContentResolver(), calendarId).equals(prefs.getString("identity:" + key, ""))) return false;
            JSONObject meta = new JSONObject(prefs.getString("meta:" + key, "{}"));
            if (!"task".equals(meta.optString("type")) || meta.optBoolean("completed", false)) return false;
            byte[] hash = MessageDigest.getInstance("SHA-256").digest(uid.getBytes("UTF-8"));
            StringBuilder tag = new StringBuilder("pace-wifi-");
            for (byte b : hash) tag.append(String.format(Locale.ROOT, "%02x", b & 255));
            try (Cursor cursor = c.getContentResolver().query(ContentUris.withAppendedId(Events.CONTENT_URI, eventId),
                    new String[]{Events.CALENDAR_ID, Events.CUSTOM_APP_URI, Events.DELETED}, null, null, null)) {
                if (cursor == null || !cursor.moveToFirst() || cursor.getLong(0) != calendarId ||
                        cursor.getInt(2) != 0 || !tag.toString().equals(cursor.getString(1))) return false;
            }
            if (!expectedVersion.equals(prefs.getString("delete_version:" + key, ""))) return false;
            if (!prefs.edit().putString("complete:" + key, expectedVersion).commit()) return false;
            try { c.startService(new Intent(c, SyncService.class)); }
            catch (IllegalStateException ignored) { }
            return true;
        } catch (Exception e) {
            return false;
        }
    }

    @Override public void onReceive(Context c, Intent intent) {
        long id = intent.getLongExtra("event", -1);
        boolean same = false;
        try (Cursor cursor = c.getContentResolver().query(ContentUris.withAppendedId(Events.CONTENT_URI, id),
                new String[]{Events.TITLE, Events.DTSTART, Events.DTEND}, null, null, null)) {
            same = cursor != null && cursor.moveToFirst() &&
                    java.util.Objects.equals(cursor.getString(0), intent.getStringExtra("title")) &&
                    cursor.getLong(1) == intent.getLongExtra("start", -1) &&
                    cursor.getLong(2) == intent.getLongExtra("end", -1);
        } catch (SecurityException ignored) { }
        boolean queued = same && request(c, intent.getLongExtra("calendar", -1), id, intent.getStringExtra("version"));
        android.widget.Toast.makeText(c, queued ? "已提交，等待同步确认" : "任务已变化，请刷新后重试",
                android.widget.Toast.LENGTH_SHORT).show();
    }
}
