package com.pace.pace

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap

/** Keeps only a user-initiated browser handoff visible. Never restart a login after process death. */
class LoginForegroundService : Service() {
    private val starts = LoginServiceStarts(
        promote = {
            val notice = notification()
            if (Build.VERSION.SDK_INT >= 34) {
                startForeground(NOTICE, notice, ServiceInfo.FOREGROUND_SERVICE_TYPE_SHORT_SERVICE)
            } else {
                startForeground(NOTICE, notice)
            }
        },
        release = { id -> if (stopSelfResult(id)) stopForeground(STOP_FOREGROUND_REMOVE) },
        post = { action -> Handler(Looper.getMainLooper()).post { action() } }
    )

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        starts.deliver(startId) {
            intent?.getStringExtra(REQUEST)?.let { waiting.remove(it) }
        }
        return START_NOT_STICKY
    }

    override fun onTimeout(startId: Int) = starts.timeout(startId)
    override fun onTimeout(startId: Int, fgsType: Int) = starts.timeout(startId)

    override fun onDestroy() {
        starts.destroy()
        super.onDestroy()
    }

    @Suppress("DEPRECATION")
    private fun notification(): Notification {
        val builder = if (Build.VERSION.SDK_INT >= 26) {
            getSystemService(NotificationManager::class.java).createNotificationChannel(
                NotificationChannel(CHANNEL, "登录授权", NotificationManager.IMPORTANCE_LOW)
            )
            Notification.Builder(this, CHANNEL)
        } else Notification.Builder(this)
        val back = Intent(this, MainActivity::class.java).addFlags(
            Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP
        )
        if (Build.VERSION.SDK_INT >= 31) {
            builder.setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE)
        }
        return builder.setContentTitle("步调正在等待登录授权")
            .setContentText("点按返回步调，可在模型设置中取消登录。")
            .setSmallIcon(android.R.drawable.ic_lock_idle_lock)
            .setContentIntent(PendingIntent.getActivity(this, 0, back, PendingIntent.FLAG_IMMUTABLE))
            .setOngoing(true)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .build()
    }

    companion object {
        private const val CHANNEL = "pace.authorization"
        private const val NOTICE = 7128
        private const val REQUEST = "request"
        private val waiting = ConcurrentHashMap<String, LoginSession>()

        internal fun prepare(app: Context, interrupted: () -> Unit): LoginSession {
            // Independent process-local handle. No redirect, OAuth state or tokens in the Intent.
            val key = UUID.randomUUID().toString()
            val session = LoginSession(start = {
                val request = Intent(app, LoginForegroundService::class.java).putExtra(REQUEST, key)
                val result = if (Build.VERSION.SDK_INT >= 26) app.startForegroundService(request)
                    else app.startService(request)
                checkNotNull(result)
            }, unregister = { waiting.remove(key) }, interrupted = interrupted)
            waiting[key] = session
            return session
        }
    }
}
