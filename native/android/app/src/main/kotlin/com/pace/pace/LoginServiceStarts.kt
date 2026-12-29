package com.pace.pace

/** Main-thread ordering for LoginForegroundService. Android requires a foreground
 * promotion even when the initiating worker has already discarded its session. */
internal class LoginServiceStarts(
    private val promote: () -> Unit,
    private val release: (Int) -> Unit,
    private val post: (() -> Unit) -> Unit
) {
    private var current: LoginSession? = null
    private var generation = 0

    fun deliver(startId: Int, take: () -> LoginSession?) {
        generation = startId
        try {
            promote()
        } catch (_: Exception) {
            val session = take()
            val previous = current
            current = null
            release(startId)
            previous?.lost()
            session?.lost()
            return
        }

        // A stale delivery still owes Android a promotion, but it cannot
        // take ownership from a newer live login or resurrect the browser.
        val session = take()
        if (session == null) {
            if (current == null) release(startId)
            return
        }
        val previous = current
        current = session
        previous?.lost()
        if (!session.started { post { stop(session) } }) stop(session)
    }

    private fun stop(session: LoginSession) {
        if (current !== session) return
        current = null
        release(generation)
    }

    fun timeout(startId: Int) {
        if (startId != generation) return
        val session = current ?: return
        stop(session)
        session.lost()
    }

    fun destroy() {
        val session = current
        current = null
        session?.lost()
    }
}
