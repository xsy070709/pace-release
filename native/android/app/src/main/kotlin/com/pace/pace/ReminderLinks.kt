package com.pace.pace

import java.security.MessageDigest
import java.util.UUID
import org.json.JSONObject

/** A full replacement rotates a device-local marker. Include the account in
 * the private comparison for files written before that marker existed.
 * Never put the account (or the digest) on an Intent or Flutter channel. */
internal class ReminderWorkspace(file: JSONObject) {
    val generation: String?
    val scope: Set<String>
    init {
        val root = ReminderPlanner.personal(file)
        generation = if (root.has("reminderGeneration")) {
            requireNotNull(root.opt("reminderGeneration") as? String).also {
                require(it.matches(Regex("[0-9a-f]{32}")))
            }
        } else null
        val binding = if (root.has("cloud")) root.getJSONObject("cloud") else null
        scope = if (binding == null && generation == null) emptySet() else {
            val identity = listOf(generation, binding?.getString("origin"), binding?.getString("username"))
                .joinToString("") { if (it == null) "-" else "${it.length}:$it" }
            val digest = MessageDigest.getInstance("SHA-256").digest(identity.toByteArray(Charsets.UTF_8))
            setOf(digest.joinToString("") { (it.toInt() and 255).toString(16).padStart(2, '0') })
        }
    }
}

/** Only the random action leaves the app. The mapping lives in private
 * preferences beside the fired keys, not in a URI or Intent extras. */
internal class ReminderLinks(stored: Set<String>) {
    private val links = stored.toMutableSet()
    fun snapshot() = links.toSet()

    fun hasPending(key: String) = links.any { it.substringAfter('|', "") == key }

    fun retain(keep: Set<String>) {
        links.removeAll { it.substringAfter('|', "") !in keep }
    }

    fun issue(point: ReminderPoint): String {
        val action = PREFIX + UUID.randomUUID()
        links.removeAll { it.substringAfter('|', "") == point.key }
        links.add("$action|${point.key}")
        return action
    }

    fun consume(action: String): String? {
        if (!matches(action)) return null
        val record = links.singleOrNull { it.substringBefore('|') == action } ?: return null
        links.remove(record)
        return record.substringAfter('|', "").takeIf { it.isNotBlank() }
    }

    companion object {
        private const val PREFIX = "com.pace.pace.OPEN_REMINDER."
        private val suffix = Regex("[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
        fun matches(action: String) = action.startsWith(PREFIX) && suffix.matches(action.drop(PREFIX.length))
    }
}

/** Cold and warm intents share a small FIFO. Do not retain Intent objects. */
internal class ReminderOpens {
    private val queue = linkedSetOf<String>()
    fun add(action: String?): Boolean {
        if (action == null || !ReminderLinks.matches(action) || action in queue) return false
        if (queue.size >= 32) queue.remove(queue.first())
        queue.add(action)
        return true
    }
    fun next(): String? = queue.firstOrNull()?.also { queue.remove(it) }
}
