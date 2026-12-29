package com.pace.pace

internal data class WidgetCountdown(val id: Long, val day: Long, val title: String) {
    companion object {
        fun ordered(entries: List<WidgetCountdown>, today: Long): List<WidgetCountdown> =
            entries.sortedWith(compareBy<WidgetCountdown> { it.day < today }
                .thenBy { if (it.day < today) -it.day else it.day }
                .thenBy { it.id })

        fun label(distance: Long): String = when {
            distance < 0 -> "已过 ${-distance} 天"
            distance == 0L -> "就是今天"
            else -> "$distance 天后"
        }
    }
}

internal enum class CountdownProximity {
    PAST, TODAY, SOON, WEEK, LATER;

    companion object {
        fun forDistance(days: Long): CountdownProximity = when {
            days < 0 -> PAST
            days == 0L -> TODAY
            days <= 2 -> SOON
            days <= 7 -> WEEK
            else -> LATER
        }
    }
}
