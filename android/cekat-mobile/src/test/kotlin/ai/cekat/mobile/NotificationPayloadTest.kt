package ai.cekat.mobile

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNull

class NotificationPayloadTest {
    @Test fun acceptsActualTemplateDataWithoutInventedPointerOrExpiry() {
        val data = mapOf("category" to "order_updates", "order_number" to "ORD-20261020-0184", "customer_note" to "😀".repeat(2000))
        val payload = NotificationPayload.parse(data)
        assertEquals("order_updates", payload.category)
        assertNull(payload.deepLink)
        assertEquals(data, payload.data)
    }
    @Test fun preservesRendererOverridesAndOptionalUninterpretedDestination() {
        for (link in listOf("mailto:shop@example.com", "", "custom:route", "{{unresolved}}", "/host-owned/path")) {
            val data = mapOf("category" to "override category", "deep_link" to link, "type" to "business-type", "title" to "business data")
            assertEquals(link, NotificationPayload.parse(data).deepLink)
            assertEquals(data, NotificationPayload.parse(data).data)
        }
        assertEquals("", NotificationPayload.parse(mapOf("category" to "")).category)
    }
    @Test fun requiresOnlyRendererCategoryAndCopiesCallerMap() {
        assertFailsWith<IllegalArgumentException> { NotificationPayload.parse(mapOf("order_number" to "ORD-1")) }
        val mutable = mutableMapOf("category" to "custom", "field" to "original")
        val payload = NotificationPayload.parse(mutable)
        mutable["field"] = "modified"
        assertEquals("original", payload.data["field"])
    }
}
