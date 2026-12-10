package com.jingyu.client_flutter

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** Pure JVM rules shared by the Android message-notification bridge. */
class MessageNotificationWireTest {
    @Test
    fun conversationIdsAreBoundedAndPrintable() {
        assertTrue(MessageNotificationWire.isValidConversationId("direct-ai_01"))
        assertFalse(MessageNotificationWire.isValidConversationId(null))
        assertFalse(MessageNotificationWire.isValidConversationId(""))
        assertFalse(MessageNotificationWire.isValidConversationId("   "))
        assertFalse(MessageNotificationWire.isValidConversationId("a".repeat(513)))
        assertFalse(MessageNotificationWire.isValidConversationId("line\nbreak"))
        assertFalse(MessageNotificationWire.isValidConversationId("nul\u0000byte"))
    }

    @Test
    fun notificationIdsAreStablePerConversationAndPositive() {
        val first = MessageNotificationWire.notificationId("conversation-a")
        val second = MessageNotificationWire.notificationId("conversation-a")
        val other = MessageNotificationWire.notificationId("conversation-b")
        assertEquals(first, second)
        assertNotEquals(first, other)
        assertTrue(first > 0)
        assertTrue(other > 0)
    }

    @Test
    fun boundedTextCollapsesWhitespaceAndAddsAnEllipsis() {
        assertEquals("hello world", MessageNotificationWire.boundedText("  hello   world \n", 40))
        assertEquals("新消息", MessageNotificationWire.boundedText("   ", 40))
        val bounded = MessageNotificationWire.boundedText("长".repeat(300), 160)
        assertEquals(160, bounded.length)
        assertTrue(bounded.endsWith("\u2026"))
        assertEquals("新消息", MessageNotificationWire.boundedText(null, 40))
    }

    @Test
    fun unreadCountsAreClampedToAUsefulRange() {
        assertEquals(1, MessageNotificationWire.unreadCount(0))
        assertEquals(1, MessageNotificationWire.unreadCount(-3))
        assertEquals(7, MessageNotificationWire.unreadCount(7))
        assertEquals(9999, MessageNotificationWire.unreadCount(100_000))
    }
}
