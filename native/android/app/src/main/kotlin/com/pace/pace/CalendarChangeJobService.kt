package com.pace.pace

import android.Manifest
import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.ComponentName
import android.content.Context
import android.content.pm.PackageManager
import android.os.Handler
import android.os.Looper
import android.provider.CalendarContract
import android.util.Log
import io.flutter.plugin.common.MethodChannel

internal object CalendarChangeJobs {
    private const val JOB_ID = 704219
    private const val TAG = "PaceCalendarJob"
    private val handler = Handler(Looper.getMainLooper())
    private val dispatch = CalendarJobDispatch<Run>()
    private var channel: MethodChannel? = null
    // A pending OS job can wake a new process. Only Dart can authorize
    // a round after loading the sealed session and the current policy.
    private var enabled: Boolean? = null

    private class Run(val service: CalendarChangeJobService, val params: JobParameters) {
        val timeout = Runnable { finish(this, "retry") }
    }

    fun bind(value: MethodChannel) {
        channel = value
    }

    fun ready() {
        dispatch.workspaceReady()
        deliver()
    }

    fun observe(context: Context, allow: Boolean) {
        enabled = allow
        if (allow) {
            if (dispatch.active == null && scheduler(context).getPendingJob(JOB_ID) == null)
                arm(context)
        } else {
            dispatch.active?.let { run ->
                dispatch.complete(run)
                handler.removeCallbacks(run.timeout)
            }
            scheduler(context).cancel(JOB_ID)
        }
    }

    private fun scheduler(context: Context) =
        context.getSystemService(Context.JOB_SCHEDULER_SERVICE) as JobScheduler

    private fun allowed(context: Context) = enabled != false &&
        context.checkSelfPermission(Manifest.permission.READ_CALENDAR) == PackageManager.PERMISSION_GRANTED

    private fun arm(context: Context): Boolean {
        if (!allowed(context)) return false
        return try {
            val info = JobInfo.Builder(JOB_ID, ComponentName(context, CalendarChangeJobService::class.java))
                .addTriggerContentUri(JobInfo.TriggerContentUri(CalendarContract.CONTENT_URI,
                    JobInfo.TriggerContentUri.FLAG_NOTIFY_FOR_DESCENDANTS))
                .setTriggerContentUpdateDelay(1000)
                .setTriggerContentMaxDelay(5000)
                .setRequiredNetworkType(JobInfo.NETWORK_TYPE_ANY)
                .setBackoffCriteria(15_000, JobInfo.BACKOFF_POLICY_EXPONENTIAL)
                .build()
            scheduler(context).schedule(info) == JobScheduler.RESULT_SUCCESS
        } catch (error: Exception) {
            Log.w(TAG, "Calendar job unavailable: " + error.javaClass.simpleName)
            false
        }
    }

    fun start(service: CalendarChangeJobService, params: JobParameters): Boolean {
        if (params.jobId != JOB_ID || !allowed(service)) return false
        val run = Run(service, params)
        if (!dispatch.begin(run)) return false
        handler.postDelayed(run.timeout, 90_000)
        try {
            PaceWorkspaceEngine.get(service, calendarWake = true)
            deliver()
        } catch (error: Exception) {
            Log.w(TAG, "Workspace startup failed: " + error.javaClass.simpleName)
            handler.post { finish(run, "retry") }
        }
        return true
    }

    private fun deliver() {
        val target = channel ?: return
        val run = dispatch.takeReady() ?: return
        target.invokeMethod("calendarJobChanged", null, object : MethodChannel.Result {
            override fun success(result: Any?) = finish(run, result as? String ?: "retry")
            override fun error(code: String, message: String?, details: Any?) = finish(run, "retry")
            override fun notImplemented() = finish(run, "retry")
        })
    }

    private fun finish(run: Run, outcome: String) {
        if (!dispatch.complete(run)) return
        handler.removeCallbacks(run.timeout)
        val retry = allowed(run.service) && when (outcome) {
            "blocked" -> false
            // Replace the content listener before completing this execution.
            "complete" -> !arm(run.service)
            else -> true
        }
        run.service.jobFinished(run.params, retry)
    }

    fun stop(service: CalendarChangeJobService, params: JobParameters): Boolean {
        val run = dispatch.active ?: return false
        if (run.service !== service || run.params.jobId != params.jobId) return false
        dispatch.complete(run)
        handler.removeCallbacks(run.timeout)
        return allowed(service)
    }
}

class CalendarChangeJobService : JobService() {
    override fun onStartJob(params: JobParameters) = CalendarChangeJobs.start(this, params)
    override fun onStopJob(params: JobParameters) = CalendarChangeJobs.stop(this, params)
}
