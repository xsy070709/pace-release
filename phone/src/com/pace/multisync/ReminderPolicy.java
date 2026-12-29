package com.pace.multisync;

final class ReminderPolicy {
    static final long LATE_WINDOW = 5 * 60 * 1000L;

    static long due(long start, long end, Integer minutes) {
        return start - (minutes == null ? (start == end ? 60L : 15L) : minutes.longValue()) * 60000L;
    }

    static boolean shouldDeliver(long now, long start, long due, boolean fired) {
        return !fired && eligible(now, start, due);
    }

    static boolean eligible(long now, long start, long due) {
        return now <= start + LATE_WINDOW && now >= due;
    }
}
