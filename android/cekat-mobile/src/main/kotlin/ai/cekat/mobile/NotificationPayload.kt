package ai.cekat.mobile

/** Rendered template data. Provider title/body, TTL, channel and message IDs are not business data. */
data class NotificationPayload private constructor(
    val category: String,
    val deepLink: String?,
    val data: Map<String, String>,
) {
    companion object {
        fun parse(data: Map<String, String>): NotificationPayload {
            val category = requireNotNull(data["category"]) { "notification category is missing" }
            return NotificationPayload(category, data["deep_link"], data.toMap())
        }
    }
}
