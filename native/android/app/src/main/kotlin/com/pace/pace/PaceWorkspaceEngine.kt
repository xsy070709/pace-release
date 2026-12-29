package com.pace.pace

import android.content.Context
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor

// The Activity presents the same isolate that the provider job wakes.
// Both entry points run on the Android main thread in the same process.
internal object PaceWorkspaceEngine {
    private var engine: FlutterEngine? = null

    fun get(context: Context, calendarWake: Boolean = false): FlutterEngine {
        engine?.let { return it }
        val app = context.applicationContext
        val workspace = FlutterEngine(app)
        try {
            CloudCredentials.register(workspace.dartExecutor.binaryMessenger)
            workspace.plugins.add(DeviceCalendarPlugin())
            // Provider jobs can commit changes or invalidate a session before
            // there is an Activity to display widgets or request permissions.
            workspace.plugins.add(PaceWidgets.Bridge())
            workspace.plugins.add(ReminderPlugin())
            val arguments = when {
                calendarWake -> listOf("--calendar-job")
                isFirstInstall(app) -> listOf("--pace-first-install")
                else -> emptyList()
            }
            workspace.dartExecutor.executeDartEntrypoint(
                DartExecutor.DartEntrypoint.createDefault(),
                arguments
            )
            engine = workspace
            return workspace
        } catch (error: Exception) {
            workspace.destroy()
            throw error
        }
    }

    private fun isFirstInstall(context: Context): Boolean {
        @Suppress("DEPRECATION")
        val info = context.packageManager.getPackageInfo(context.packageName, 0)
        return info.firstInstallTime > 0 && info.firstInstallTime == info.lastUpdateTime &&
            context.getSharedPreferences("pace_assistant", Context.MODE_PRIVATE).all.isEmpty()
    }
}
