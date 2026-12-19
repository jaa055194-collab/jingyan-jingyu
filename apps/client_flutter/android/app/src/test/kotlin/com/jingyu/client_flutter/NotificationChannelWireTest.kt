package com.jingyu.client_flutter

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * R3/N1 pure JVM rules for the unified notification channels, per-channel row
 * ids, intent-key revisions and tracked-row entries. No Android framework call
 * is made here, so these run without an emulator.
 */
class NotificationChannelWireTest {
    @Test
    fun channelsMapWireNamesToStableAndroidIdsAndLabels() {
        assertEquals(NotificationChannels.MESSAGE, NotificationChannels.forWire("normal"))
        assertEquals(NotificationChannels.PROACTIVE, NotificationChannels.forWire("proactive"))
        assertEquals(NotificationChannels.CALL, NotificationChannels.forWire("call"))
        assertEquals(NotificationChannels.TASK, NotificationChannels.forWire("task"))
        assertEquals(NotificationChannels.CONNECTION, NotificationChannels.forWire("persistent"))
        assertNull(NotificationChannels.forWire("unknown"))
        assertNull(NotificationChannels.forWire(null))

        assertEquals("新消息", NotificationChannels.label(NotificationChannels.MESSAGE))
        assertEquals("AI 主动消息", NotificationChannels.label(NotificationChannels.PROACTIVE))
        assertEquals("来电与未接来电", NotificationChannels.label(NotificationChannels.CALL))
        assertEquals("Agent 任务", NotificationChannels.label(NotificationChannels.TASK))
        assertEquals("连接保活", NotificationChannels.label(NotificationChannels.CONNECTION))
        assertTrue(NotificationChannels.MESSAGE_CHANNELS.contains(NotificationChannels.TASK))
        assertTrue(NotificationChannels.privateOnLockScreen(NotificationChannels.PROACTIVE))
        assertTrue(NotificationChannels.privateOnLockScreen(NotificationChannels.TASK))
        assertFalse(NotificationChannels.privateOnLockScreen(NotificationChannels.CONNECTION))
    }

    @Test
    fun messageChannelsAreValidatedAndUnknownFallsBackToOrdinary() {
        assertTrue(MessageNotificationWire.isValidChannel(null))
        assertTrue(MessageNotificationWire.isValidChannel("normal"))
        assertTrue(MessageNotificationWire.isValidChannel("proactive"))
        assertTrue(MessageNotificationWire.isValidChannel("task"))
        assertFalse(MessageNotificationWire.isValidChannel("call"))
        assertFalse(MessageNotificationWire.isValidChannel("persistent"))
        assertFalse(MessageNotificationWire.isValidChannel("bogus"))
        assertEquals("normal", MessageNotificationWire.normalizedChannel("bogus"))
        assertEquals("task", MessageNotificationWire.normalizedChannel("task"))
        assertEquals(NotificationChannels.PROACTIVE, MessageNotificationWire.channelId("proactive"))
    }

    @Test
    fun rowIdsArePositiveStableAndSeparatedPerChannel() {
        val ordinary = MessageNotificationWire.notificationId("conversation-a")
        assertEquals(ordinary, MessageNotificationWire.notificationId("normal", "conversation-a"))
        val proactive = MessageNotificationWire.notificationId("proactive", "conversation-a")
        val task = MessageNotificationWire.notificationId("task", "conversation-a")
        assertEquals(proactive, MessageNotificationWire.notificationId("proactive", "conversation-a"))
        assertTrue(ordinary > 0 && proactive > 0 && task > 0)
        assertNotEquals(ordinary, proactive)
        assertNotEquals(ordinary, task)
        assertNotEquals(proactive, task)
        assertNotEquals(ordinary, MessageNotificationWire.notificationId("normal", "conversation-b"))
    }

    @Test
    fun rowEntriesRoundTripAndLegacyPlainIdsStayOrdinary() {
        for (channel in MessageNotificationWire.MESSAGE_WIRES) {
            val entry = MessageNotificationWire.rowEntry(channel, "conv|odd:1")
            assertEquals(channel to "conv|odd:1", MessageNotificationWire.parseRowEntry(entry))
        }
        assertEquals("normal" to "conversation-a", MessageNotificationWire.parseRowEntry("conversation-a"))
        assertEquals("task" to "a", MessageNotificationWire.parseRowEntry("task|a"))
        assertNull(MessageNotificationWire.parseRowEntry("call|a"))
        assertNull(MessageNotificationWire.parseRowEntry("normal|"))
        assertNull(MessageNotificationWire.parseRowEntry("normal|line\nbreak"))
    }

    @Test
    fun intentKeyRevisionsAdmitOnlyNewOrStrictlyHigherRevisions() {
        assertTrue(MessageNotificationWire.shouldAdmitRevision(null, 0))
        assertTrue(MessageNotificationWire.shouldAdmitRevision(null, 3))
        assertFalse(MessageNotificationWire.shouldAdmitRevision(0, 0))
        assertFalse(MessageNotificationWire.shouldAdmitRevision(3, 2))
        assertFalse(MessageNotificationWire.shouldAdmitRevision(3, 3))
        assertTrue(MessageNotificationWire.shouldAdmitRevision(3, 4))
        assertFalse(MessageNotificationWire.shouldAdmitRevision(null, -1))

        val entry = MessageNotificationWire.revisionEntry("msg:alice:conv|1:7", 4)
        assertEquals("msg:alice:conv|1:7" to 4, MessageNotificationWire.parseRevisionEntry(entry))
        assertNull(MessageNotificationWire.parseRevisionEntry("no-separator"))
        assertNull(MessageNotificationWire.parseRevisionEntry("msg:alice:c:1|not-a-number"))
        assertNull(MessageNotificationWire.parseRevisionEntry("|2"))
        assertNull(MessageNotificationWire.parseRevisionEntry("msg:alice:c:1|-2"))
    }

    @Test
    fun intentKeyValidationBoundsControlCharacters() {
        assertTrue(MessageNotificationWire.isValidIntentKey(null))
        assertTrue(MessageNotificationWire.isValidIntentKey(""))
        assertTrue(MessageNotificationWire.isValidIntentKey("msg:alice:conv:1"))
        assertFalse(MessageNotificationWire.isValidIntentKey("a".repeat(513)))
        assertFalse(MessageNotificationWire.isValidIntentKey("bad\nkey"))
    }

    @Test
    fun groupKeySeparatesProductChannels() {
        assertEquals("jingyu_messages", MessageNotifications.groupKey("normal"))
        assertEquals("jingyu_messages_proactive", MessageNotifications.groupKey("proactive"))
        assertEquals("jingyu_messages_task", MessageNotifications.groupKey("task"))
        assertEquals("jingyu_messages", MessageNotifications.groupKey("bogus"))
    }
}
