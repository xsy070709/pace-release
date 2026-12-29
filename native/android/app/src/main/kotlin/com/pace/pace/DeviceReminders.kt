package com.pace.pace

import android.Manifest
import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import org.json.JSONObject
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.concurrent.Executors

// The receiver can run after a reboot, before Flutter has started. Never
// guess a profile from a previous session, an Intent or files on disk.
internal fun reminderStore(files: File, store: String?): File {
    if (store == "primary") return File(files, "pace-v1.json")
    require(store != null && store.matches(Regex("cloud-test-[a-zA-Z0-9_-]+")))
    return File(File(files, store), "pace-v1.json")
}

@Suppress("DEPRECATION")
private fun calendarFile(app: Context): File {
    val info = app.packageManager.getApplicationInfo(app.packageName, PackageManager.GET_META_DATA)
    return reminderStore(app.filesDir, info.metaData?.getString("com.pace.pace.STORE"))
}

/** One inexact wake-up for all local items. The broadcast contains no row,
 * title, deadline or account data. Even a late alarm must re-read the file. */
internal object DeviceReminders {
    const val ACTION = "com.pace.pace.LOCAL_REMINDERS"
    private const val ID = 7227
    private const val CHANNEL = "pace.plans"
    private const val PREFIX = "pace.plan."
    private val worker = Executors.newSingleThreadExecutor()

    fun submit(context: Context, operation: String = "refresh", done: (Map<String, Any>) -> Unit = {}) {
        val app = context.applicationContext
        worker.execute {
            val result = try { reconcile(app, operation) }
                catch (_: Exception) { mapOf("state" to "error") }
            done(result)
        }
    }

    private const val PREFS = "pace-local-reminders"
    private const val WORKSPACE = "notification-workspace"
    private const val LINKS = "open-notification"

    // Serialize taps with posting and rescheduling. The exported launch
    // activity is not trusted to supply an item number or calendar data.
    fun open(context: Context, action: String, done: (Map<String, Any>) -> Unit) {
        val app = context.applicationContext
        worker.execute {
            val result = try { resolve(app, action) }
                catch (_: Exception) { mapOf("state" to "expired") }
            done(result)
        }
    }

    private fun resolve(app: Context, action: String): Map<String, Any> {
        val prefs = app.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val links = ReminderLinks(prefs.getStringSet(LINKS, emptySet()).orEmpty())
        val key = links.consume(action) ?: return mapOf("state" to "ignored")
        check(prefs.edit().putStringSet(LINKS, links.snapshot()).commit())
        val expired = mapOf("state" to "expired")
        if (!prefs.getBoolean("enabled", false) || key !in prefs.getStringSet("fired", emptySet()).orEmpty() ||
            !allowed(app, app.getSystemService(NotificationManager::class.java))) return expired
        val file = calendarFile(app)
        if (!file.isFile) return expired
        // Recompute even if the app was killed or a later refresh is queued.
        val root = JSONObject(file.readText(Charsets.UTF_8))
        val workspace = ReminderWorkspace(root)
        if (workspace.scope != prefs.getStringSet(WORKSPACE, emptySet()).orEmpty()) return expired
        val plan = ReminderPlanner.plan(root, TimeZone.getDefault(),
            System.currentTimeMillis(), emptySet())
        val point = plan.due.singleOrNull { it.key == key } ?: return expired
        return buildMap {
            put("state", "open")
            put("id", point.slot.drop(1).toLong())
            put("kind", if (point.slot.startsWith("t")) "due" else "start")
            put("minute", point.minute)
            put("lead", point.lead)
            put("target", point.target)
            workspace.generation?.let { put("generation", it) }
        }
    }

    private fun allowed(app: Context, manager: NotificationManager): Boolean {
        if (Build.VERSION.SDK_INT >= 33 && app.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS)
            != PackageManager.PERMISSION_GRANTED) return false
        if (!manager.areNotificationsEnabled()) return false
        if (Build.VERSION.SDK_INT >= 26) {
            manager.createNotificationChannel(NotificationChannel(CHANNEL, "日程与任务提醒",
                NotificationManager.IMPORTANCE_DEFAULT))
            if (manager.getNotificationChannel(CHANNEL)?.importance == NotificationManager.IMPORTANCE_NONE) return false
        }
        return true
    }

    private fun reconcile(app: Context, operation: String): Map<String, Any> {
        val prefs = app.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        if (operation == "enable" || operation == "disable") {
            check(prefs.edit().putBoolean("enabled", operation == "enable").commit())
        }
        val enabled = prefs.getBoolean("enabled", false)
        if (!enabled && operation != "disable") return mapOf("state" to "off")
        val manager = app.getSystemService(NotificationManager::class.java)
        val alarms = app.getSystemService(AlarmManager::class.java)
        val alarm = PendingIntent.getBroadcast(app, ID,
            Intent(app, ReminderReceiver::class.java).setAction(ACTION), PendingIntent.FLAG_IMMUTABLE)
        val links = ReminderLinks(prefs.getStringSet(LINKS, emptySet()).orEmpty())
        fun reconcilePosted(plan: ReminderPlan? = null) {
            val keep = plan?.keep.orEmpty()
            links.retain(keep)
            for (notice in manager.activeNotifications) {
                val tag = notice.tag ?: continue
                if (notice.id != ID || !tag.startsWith(PREFIX)) continue
                val key = tag.removePrefix(PREFIX)
                if (key !in keep) {
                    manager.cancel(tag, ID)
                    continue
                }
                // A rename keeps the original alarm, history and one-shot tap.
                // Never recreate a dismissed notice from the fired set alone.
                if (plan == null || key !in plan.history) continue
                val title = plan.titles.getValue(key).take(128)
                val current = notice.notification
                if (current.extras?.getCharSequence(Notification.EXTRA_TITLE)?.toString() == title ||
                    !links.hasPending(key)) continue
                try {
                    val refreshed = Notification.Builder.recoverBuilder(app, current)
                        .setContentTitle(title).setOnlyAlertOnce(true).build()
                    manager.notify(tag, ID, refreshed)
                } catch (_: RuntimeException) {
                    // Discard an unreadable stale notice without blocking other reminders.
                    manager.cancel(tag, ID)
                }
            }
        }
        if (!enabled || !allowed(app, manager)) {
            alarms.cancel(alarm)
            reconcilePosted()
            check(prefs.edit().putStringSet(LINKS, emptySet()).commit())
            return mapOf("state" to if (enabled) "blocked" else "off")
        }

        // Never revive a deleted item from a stale .bak or a pending .tmp.
        val now = System.currentTimeMillis()
        val zone = TimeZone.getDefault()
        val plan = try {
            val file = calendarFile(app)
            val raw = if (file.exists()) file.readText(Charsets.UTF_8) else """{"data":[]}"""
            val root = JSONObject(raw)
            val scope = ReminderWorkspace(root).scope
            if (scope != prefs.getStringSet(WORKSPACE, emptySet()).orEmpty()) {
                // Equal local IDs, due minutes and leads are possible after
                // a pull. Retire the old notification before reusing its tag.
                reconcilePosted()
                check(prefs.edit().putStringSet(WORKSPACE, scope)
                    .putStringSet("fired", emptySet()).putStringSet(LINKS, emptySet()).commit())
            }
            ReminderPlanner.plan(root, zone, now, prefs.getStringSet("fired", emptySet()).orEmpty())
        } catch (_: Exception) {
            alarms.cancel(alarm)
            reconcilePosted()
            check(prefs.edit().putStringSet(LINKS, emptySet()).commit())
            return mapOf("state" to "error")
        }
        if (plan.next == null) alarms.cancel(alarm)
        else alarms.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, plan.next, alarm)
        reconcilePosted(plan)
        val fired = plan.history.toMutableSet()
        for (point in plan.due) {
            manager.notify(PREFIX + point.key, ID, notification(app, point, zone, links.issue(point)))
            fired.add(point.key)
        }
        check(prefs.edit().putStringSet("fired", fired).putStringSet(LINKS, links.snapshot()).commit())
        return mapOf("state" to "enabled", "pending" to plan.pending, "skipped" to plan.skipped)
    }

    @Suppress("DEPRECATION")
    private fun notification(app: Context, point: ReminderPoint, zone: TimeZone, action: String): Notification {
        fun builder() = if (Build.VERSION.SDK_INT >= 26) Notification.Builder(app, CHANNEL)
            else Notification.Builder(app)
        val back = Intent(app, MainActivity::class.java).setAction(action).addFlags(
            Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
        val label = if (point.slot.startsWith("t")) "任务截止" else "日程开始"
        val clock = SimpleDateFormat("MM-dd HH:mm", Locale.CHINA).apply { timeZone = zone }
        val icon = android.R.drawable.ic_dialog_info
        val public = builder().setSmallIcon(icon).setContentTitle("步调提醒").build()
        return builder().setSmallIcon(icon)
            .setContentTitle(point.title.take(128))
            .setContentText("$label · ${clock.format(Date(point.target))}")
            .setContentIntent(PendingIntent.getActivity(app, ID, back,
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_ONE_SHOT))
            .setOnlyAlertOnce(true).setAutoCancel(true)
            .setVisibility(Notification.VISIBILITY_PRIVATE).setPublicVersion(public).build()
    }
}

class ReminderReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        when (intent.action) {
            DeviceReminders.ACTION, Intent.ACTION_BOOT_COMPLETED, Intent.ACTION_TIME_CHANGED,
            Intent.ACTION_TIMEZONE_CHANGED, Intent.ACTION_MY_PACKAGE_REPLACED -> {
                val pending = goAsync()
                DeviceReminders.submit(context) { pending.finish() }
            }
        }
    }
}
