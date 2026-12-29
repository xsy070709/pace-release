package com.pace.multisync;

public class ReminderPolicyTest {
    public static void main(String[] args) {
        long start = 10_000_000L;
        if (ReminderPolicy.due(start, start + 60_000, null) != start - 15 * 60_000L) throw new AssertionError();
        if (ReminderPolicy.due(start, start, null) != start - 60 * 60_000L) throw new AssertionError();
        if (ReminderPolicy.due(start, start, 0) != start) throw new AssertionError();
        if (!ReminderPolicy.eligible(start, start, start)) throw new AssertionError();
        if (!ReminderPolicy.eligible(start + 60_000, start, start)) throw new AssertionError();
        if (ReminderPolicy.eligible(start + ReminderPolicy.LATE_WINDOW + 1, start, start)) throw new AssertionError();
        if (ReminderPolicy.eligible(start - 1, start, start)) throw new AssertionError();
        if (!ReminderPolicy.shouldDeliver(start, start, start, false)) throw new AssertionError();
        if (ReminderPolicy.shouldDeliver(start, start, start, true)) throw new AssertionError();
        if (ReminderPolicy.shouldDeliver(start - 1, start, start, false)) throw new AssertionError();
    }
}
