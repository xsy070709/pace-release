package com.pace.pace

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.pm.PackageManager
import android.database.ContentObserver
import android.os.Handler
import android.os.Looper
import android.provider.CalendarContract
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import java.util.TimeZone
import java.util.concurrent.Executors

internal class DeviceCalendarPlugin : FlutterPlugin, ActivityAware,
    PluginRegistry.RequestPermissionsResultListener {
    private val executor = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private lateinit var app: Context
    private lateinit var calendar: DeviceCalendar
    private lateinit var channel: MethodChannel
    private var observer: ContentObserver? = null
    private var binding: ActivityPluginBinding? = null
    @Volatile private var activity: Activity? = null
    private var request: MethodChannel.Result? = null

    private fun granted(write: Boolean = false): Boolean =
        app.checkSelfPermission(Manifest.permission.READ_CALENDAR) == PackageManager.PERMISSION_GRANTED &&
            (!write || app.checkSelfPermission(Manifest.permission.WRITE_CALENDAR) == PackageManager.PERMISSION_GRANTED)

    private fun observe(allow: Boolean): Boolean {
        val enabled = allow && granted()
        CalendarChangeJobs.observe(app, enabled)
        if (!enabled) {
            observer?.let { app.contentResolver.unregisterContentObserver(it) }
            observer = null
            return false
        }
        if (observer != null) return true
        val monitor = object : ContentObserver(main) {
            override fun onChange(selfChange: Boolean) {
                if (observer !== this) return
                if (granted()) channel.invokeMethod("calendarChanged", null)
                else observe(false)
            }
        }
        try {
            app.contentResolver.registerContentObserver(CalendarContract.CONTENT_URI, true, monitor)
            observer = monitor
        } catch (_: SecurityException) {
            // The OS job and resume path still check the live permission.
        }
        return true
    }

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        app = binding.applicationContext
        calendar = DeviceCalendar(app.contentResolver, app.packageName)
        channel = MethodChannel(binding.binaryMessenger, "pace/device_calendar")
        CalendarChangeJobs.bind(channel)
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "workspaceReady" -> {
                    CalendarChangeJobs.ready()
                    result.success(null)
                }
                "observeChanges" -> result.success(observe(call.arguments == true))
                "access" -> result.success(mapOf(
                    "read" to granted(), "write" to granted(true), "zone" to TimeZone.getDefault().id
                ))
                "permission", "writePermission" -> requestPermission(call.method == "writePermission", result)
                "calendars", "snapshot", "removeLinked", "insert", "update" -> {
                    val write = call.method != "calendars" && call.method != "snapshot"
                    val owner = activity
                    fun authorized() = granted(write) && (!write || owner != null && owner === activity)
                    val error = if (call.method == "insert") "insert_not_started" else "permission"
                    if (!authorized()) {
                        result.error(error, "日历会话或权限已失效", null)
                        return@setMethodCallHandler
                    }
                    executor.execute {
                        try {
                            if (!authorized()) {
                                main.post { result.error(error, "日历会话或权限已失效", null) }
                                return@execute
                            }
                            val response = when (call.method) {
                                "calendars" -> calendar.calendars()
                                "snapshot" -> calendar.snapshot(call.argument<String>("calendar") ?: "",
                                    call.argument<Boolean>("includeDescription") == true,
                                    call.argument<Boolean>("includeRemoved") == true)
                                "removeLinked" -> calendar.removeLinked(call.arguments as Map<*, *>)
                                "insert" -> calendar.insert(call.arguments as Map<*, *>)
                                else -> calendar.update(call.arguments as Map<*, *>)
                            }
                            main.post {
                                if (!write && !granted()) result.error(error, "此日历的权限已变化", null)
                                else result.success(response)
                            }
                        } catch (_: SecurityException) {
                            main.post { result.error("permission", "此日历的权限已变化", null) }
                        } catch (_: Exception) {
                            main.post { result.error("calendar", "系统日历操作失败，请重新读取", null) }
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun requestPermission(write: Boolean, result: MethodChannel.Result) {
        val owner = activity
        if (owner == null) {
            result.success(false)
        } else if (request != null) {
            result.error("busy", "日历权限请求正在进行", null)
        } else if (granted(write)) {
            result.success(true)
        } else {
            request = result
            val permissions = if (write) arrayOf(Manifest.permission.READ_CALENDAR, Manifest.permission.WRITE_CALENDAR)
                else arrayOf(Manifest.permission.READ_CALENDAR)
            try {
                owner.requestPermissions(permissions, if (write) 7127 else 7126)
            } catch (_: Exception) {
                request = null
                result.error("permission", "无法申请日历权限", null)
            }
        }
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray): Boolean {
        if (requestCode != 7126 && requestCode != 7127) return false
        request?.success(granted(requestCode == 7127))
        request = null
        return true
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        this.binding = binding
        activity = binding.activity
        binding.addRequestPermissionsResultListener(this)
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) = onAttachedToActivity(binding)

    override fun onDetachedFromActivityForConfigChanges() = onDetachedFromActivity()

    override fun onDetachedFromActivity() {
        activity = null
        binding?.removeRequestPermissionsResultListener(this)
        binding = null
        request?.success(false)
        request = null
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        observer?.let { app.contentResolver.unregisterContentObserver(it) }
        observer = null
        channel.setMethodCallHandler(null)
        executor.shutdown()
    }
}
