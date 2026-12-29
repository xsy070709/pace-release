package com.pace.pace

// Main-thread state shared by Flutter readiness and Android job callbacks.
internal class CalendarJobDispatch<T : Any> {
    var active: T? = null
        private set
    private var ready = false
    private var delivered = false

    fun begin(run: T): Boolean {
        if (active != null) return false
        active = run
        delivered = false
        return true
    }

    fun workspaceReady() {
        ready = true
    }

    fun takeReady(): T? {
        if (!ready || delivered) return null
        val run = active ?: return null
        delivered = true
        return run
    }

    fun complete(run: T): Boolean {
        if (active !== run) return false
        active = null
        return true
    }
}
