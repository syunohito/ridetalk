package com.ridetalk.android;

import static org.junit.Assert.assertArrayEquals;
import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertNull;

import org.junit.Test;

import java.nio.charset.StandardCharsets;

public final class LanPacketTest {
    @Test public void decodesPacketWrittenBySwiftJsonEncoder() throws Exception {
        String json = "{"
                + "\"version\":1,"
                + "\"kind\":\"hello\","
                + "\"packetID\":\"11111111-1111-1111-1111-111111111111\","
                + "\"groupCode\":\"123456\","
                + "\"groupName\":\"山道チーム\","
                + "\"senderID\":\"22222222-2222-2222-2222-222222222222\","
                + "\"senderName\":\"iPhone\","
                + "\"sequence\":0,"
                + "\"sentAtMilliseconds\":1000"
                + "}";

        LanPacket packet = LanPacket.decode(json.getBytes(StandardCharsets.UTF_8), json.getBytes(StandardCharsets.UTF_8).length);

        assertEquals("hello", packet.kind);
        assertEquals("123456", packet.groupCode);
        assertEquals("山道チーム", packet.groupName);
        assertEquals("iPhone", packet.senderName);
        assertNull(packet.audio);
        assertNull(packet.voiceSequence);
    }

    @Test public void voicePacketRoundTripsWithoutChangingOpusBytes() throws Exception {
        byte[] opus = new byte[] {1, 2, 3, 4, (byte) 0xff};
        LanPacket original = LanPacket.voice(
                "654321",
                "混在グループ",
                "33333333-3333-3333-3333-333333333333",
                "Android",
                7,
                9,
                0.42f,
                opus
        );
        byte[] encoded = original.encode();
        LanPacket decoded = LanPacket.decode(encoded, encoded.length);

        assertEquals("voice", decoded.kind);
        assertEquals(7, decoded.sequence);
        assertEquals(Long.valueOf(9), decoded.voiceSequence);
        assertEquals(0.42f, decoded.level, 0.001f);
        assertArrayEquals(opus, decoded.audio);
    }
}
