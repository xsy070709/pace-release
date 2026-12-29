package com.pace.pace

import android.Manifest
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry

/** Permission is requested only by the explicit enable action. Saving an
 * event, starting the app and receiving a boot broadcast never prompt. */
internal class ReminderPlugin : FlutterPlugin, ActivityAware,
    PluginRegistry.RequestPermissionsResultListener, PluginRegistry.NewIntentListener {
    private val opens = ReminderOpens()
    private var activity: ActivityPluginBinding? = null
    private var channel: MethodChannel? = null
    private var request: MethodChannel.Result? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        val app = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, "pace/reminders").also { bridge ->
            bridge.setMethodCallHandler { call, reply ->
                when (call.method) {
                    "enable" -> {
                        val owner = activity?.activity
                        if (owner == null || request != null) {
                            reply.success(mapOf("state" to "error"))
                        } else if (Build.VERSION.SDK_INT >= 33 &&
                            owner.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
                            request = reply
                            try {
                                owner.requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), PERMISSION)
                            } catch (_: Exception) {
                                request = null
                                reply.success(mapOf("state" to "blocked"))
                            }
                        } else submit("enable", reply)
                    }
                    "takeOpen" -> {
                        val action = opens.next()
                        if (action == null) reply.success(mapOf("state" to "empty"))
                        else DeviceReminders.open(app, action) { result ->
                            Handler(Looper.getMainLooper()).post { reply.success(result) }
                        }
                    }
                    // A background commit can move a previously armed alarm.
                    // Only refresh may run without a visible settings action.
                    "refresh" -> submit("refresh", reply, app)
                    "disable" -> submit("disable", reply)
                    else -> reply.notImplemented()
                }
            }
        }
    }

    private fun submit(operation: String, reply: MethodChannel.Result, owner: Context? = activity?.activity) {
        if (owner == null) {
            reply.success(mapOf("state" to "error"))
            return
        }
        DeviceReminders.submit(owner.applicationContext, operation) { result ->
            Handler(Looper.getMainLooper()).post { reply.success(result) }
        }
    }

    override fun onRequestPermissionsResult(code: Int, permissions: Array<out String>, results: IntArray): Boolean {
        if (code != PERMISSION) return false
        val reply = request ?: return false
        request = null
        val granted = permissions.singleOrNull() == Manifest.permission.POST_NOTIFICATIONS &&
            results.singleOrNull() == PackageManager.PERMISSION_GRANTED
        if (granted) submit("enable", reply) else reply.success(mapOf("state" to "blocked"))
        return true
    }

    override fun onNewIntent(intent: Intent): Boolean {
        if (!opens.add(intent.action)) return false
        channel?.invokeMethod("openReady", null)
        return true
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding
        binding.addRequestPermissionsResultListener(this)
        binding.addOnNewIntentListener(this)
        // Keep the launch-time reconciliation on user entry. A cold job
        // refreshes from the file after a successful workspace save.
        DeviceReminders.submit(binding.activity.applicationContext)
        // Flutter also pulls on first frame, even when no listener is ready yet.
        if (opens.add(binding.activity.intent?.action)) channel?.invokeMethod("openReady", null)
    }

    override fun onDetachedFromActivity() {
        activity?.removeRequestPermissionsResultListener(this)
        activity?.removeOnNewIntentListener(this)
        activity = null
        request?.success(mapOf("state" to "error"))
        request = null
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) = onAttachedToActivity(binding)
    override fun onDetachedFromActivityForConfigChanges() = onDetachedFromActivity()

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
    }

    companion object { private const val PERMISSION = 7228 }
}
