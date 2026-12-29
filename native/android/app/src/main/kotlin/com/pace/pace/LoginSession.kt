package com.pace.pace

import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/** One short foreground session per attempt. Only the assistant worker waits for Android. */
internal class LoginSession(
    private val start: () -> Unit,
    private val unregister: () -> Unit,
    private val interrupted: () -> Unit
) : AutoCloseable {
    private val ready = CountDownLatch(1)
    private var stop: (() -> Unit)? = null
    private var closed = false

    fun awaitStart(waitMillis: Long = 3500): Boolean {
        try {
            if (synchronized(this) { closed }) return false
            start()
            if (ready.await(waitMillis, TimeUnit.MILLISECONDS) &&
                synchronized(this) { !closed && stop != null }) return true
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
        } catch (_: Exception) {
            // Android can refuse the launch. Do not include Intent or exception details in UI.
        }
        close()
        return false
    }

    /** A late start must tear itself down and must never open a browser. */
    @Synchronized fun started(stopService: () -> Unit): Boolean {
        if (closed || stop != null) return false
        stop = stopService
        ready.countDown()
        return true
    }

    fun lost() = end(true)
    override fun close() = end(false)

    private fun end(bySystem: Boolean) {
        val release = synchronized(this) {
            if (closed) return
            closed = true
            ready.countDown()
            stop.also { stop = null }
        }
        unregister()
        release?.invoke()
        if (bySystem) interrupted()
    }
}
