package com.pace.multisync;

import android.content.ContentResolver;
import android.content.ContentUris;
import android.content.ContentValues;
import android.content.Context;
import android.content.SharedPreferences;
import android.database.Cursor;
import android.net.Uri;
import android.provider.CalendarContract.Events;
import java.util.UUID;

final class Probe {
    static String step(Context context, long a, long b) {
        SharedPreferences p = context.getSharedPreferences("probe", 0);
        int phase = p.getInt("phase", 0);
        if (phase == 3) return "PASS 手机两本测试日历双向同步成功";
        if (phase == -1) return "FAIL 测试未完成";
        try {
            ContentResolver resolver = context.getContentResolver();
            if (phase == 0) {
                String title = "PACE-Test-" + UUID.randomUUID().toString();
                long start = (System.currentTimeMillis() / 60000 + 1440) * 60000;
                ContentValues values = new ContentValues();
                values.put(Events.CALENDAR_ID, a);
                values.put(Events.TITLE, title);
                values.put(Events.DTSTART, start);
                values.put(Events.DTEND, start + 1800000);
                values.put(Events.EVENT_TIMEZONE, "Asia/Shanghai");
                Uri uri = resolver.insert(Events.CONTENT_URI, values);
                if (uri == null) throw new IllegalStateException("无法新建测试日程");
                p.edit().putInt("phase", 1).putString("title", title)
                        .putLong("start", start).putLong("row", ContentUris.parseId(uri))
                        .putLong("began", System.currentTimeMillis()).commit();
                return "已在测试日历 A 新建日程，等待 B 同步";
            }
            if (System.currentTimeMillis() - p.getLong("began", 0) > 60000)
                throw new IllegalStateException("等待同步超时");
            String title = p.getString("title", "");
            long start = p.getLong("start", 0);
            if (phase == 1) {
                try (Cursor c = resolver.query(Events.CONTENT_URI,
                        new String[]{Events._ID, Events.DTSTART, Events.DTEND},
                        Events.CALENDAR_ID + "=? AND " + Events.TITLE + "=? AND " + Events.DELETED + "=0",
                        new String[]{Long.toString(b), title}, null)) {
                    if (c == null) throw new IllegalStateException("无法读取测试日历 B");
                    if (!c.moveToFirst()) return "等待测试日历 B 收到日程";
                    long id = c.getLong(0), begin = c.getLong(1), end = c.getLong(2);
                    if (c.moveToNext()) throw new IllegalStateException("测试日程重复");
                    if (begin != start || end != start + 1800000)
                        throw new IllegalStateException("测试日程时间不一致");
                    ContentValues values = new ContentValues();
                    values.put(Events.TITLE, title + "：已改期");
                    values.put(Events.DTSTART, start + 3600000);
                    values.put(Events.DTEND, start + 5400000);
                    int count = resolver.update(Events.CONTENT_URI, values,
                            Events._ID + "=? AND " + Events.CALENDAR_ID + "=? AND " + Events.TITLE + "=?",
                            new String[]{Long.toString(id), Long.toString(b), title});
                    if (count != 1) throw new IllegalStateException("无法修改测试日程");
                }
                p.edit().putInt("phase", 2).commit();
                return "已在测试日历 B 修改标题和时间，等待 A 更新";
            }
            try (Cursor c = resolver.query(Events.CONTENT_URI,
                    new String[]{Events._ID, Events.TITLE, Events.DTSTART, Events.DTEND},
                    Events.CALENDAR_ID + "=? AND " + Events._ID + "=? AND " + Events.DELETED + "=0",
                    new String[]{Long.toString(a), Long.toString(p.getLong("row", 0))}, null)) {
                if (c == null || !c.moveToFirst()) throw new IllegalStateException("原测试日程丢失");
                if (!title.concat("：已改期").equals(c.getString(1)) || c.getLong(2) != start + 3600000
                        || c.getLong(3) != start + 5400000) return "等待测试日历 A 更新";
            }
            try (Cursor c = resolver.query(Events.CONTENT_URI, new String[]{Events._ID},
                    Events.CALENDAR_ID + "=? AND (" + Events.TITLE + "=? OR " + Events.TITLE + "=?) AND " + Events.DELETED + "=0",
                    new String[]{Long.toString(a), title, title + "：已改期"}, null)) {
                if (c == null || c.getCount() != 1) throw new IllegalStateException("测试日程重复");
            }
            p.edit().putInt("phase", 3).commit();
            return "PASS 手机两本测试日历双向同步成功";
        } catch (Exception e) {
            p.edit().putInt("phase", -1).commit();
            return "FAIL " + (e.getMessage() == null ? e.getClass().getSimpleName() : e.getMessage());
        }
    }
}
