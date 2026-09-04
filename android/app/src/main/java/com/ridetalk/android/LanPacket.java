package com.ridetalk.android;

import android.util.Base64;

import org.json.JSONException;
import org.json.JSONObject;

import java.nio.charset.StandardCharsets;
import java.util.UUID;

final class LanPacket {
    static final int PROTOCOL_VERSION = 1;
    static final int PORT = 42424;
    static final String SERVICE_TYPE = "_ridetalk._udp.";

    final int version;
    final String kind;
    final String packetID;
    final String groupCode;
    final String groupName;
    final String senderID;
    final String senderName;
    final long sequence;
    final long sentAtMilliseconds;
    final Long voiceSequence;
    final Float level;
    final byte[] audio;
    final Boolean muted;
    final Long pingTimestamp;

    private LanPacket(
            String kind,
            String packetID,
            String groupCode,
            String groupName,
            String senderID,
            String senderName,
            long sequence,
            long sentAtMilliseconds,
            Long voiceSequence,
            Float level,
            byte[] audio,
            Boolean muted,
            Long pingTimestamp
    ) {
        this.version = PROTOCOL_VERSION;
        this.kind = kind;
        this.packetID = packetID;
        this.groupCode = groupCode;
        this.groupName = groupName;
        this.senderID = senderID;
        this.senderName = senderName;
        this.sequence = sequence;
        this.sentAtMilliseconds = sentAtMilliseconds;
        this.voiceSequence = voiceSequence;
        this.level = level;
        this.audio = audio;
        this.muted = muted;
        this.pingTimestamp = pingTimestamp;
    }

    static LanPacket hello(String code, String group, String id, String name) {
        return packet("hello", code, group, id, name, 0, null, null, null, null, null);
    }

    static LanPacket voice(
            String code, String group, String id, String name,
            long sequence, long voiceSequence, float level, byte[] audio
    ) {
        return packet("voice", code, group, id, name, sequence, voiceSequence, level, audio, null, null);
    }

    static LanPacket mute(String code, String group, String id, String name, long sequence, boolean muted) {
        return packet("mute", code, group, id, name, sequence, null, null, null, muted, null);
    }

    static LanPacket leaving(String code, String group, String id, String name, long sequence) {
        return packet("leaving", code, group, id, name, sequence, null, null, null, null, null);
    }

    static LanPacket pong(LanPacket ping, String id, String name, long sequence) {
        return packet("pong", ping.groupCode, ping.groupName, id, name, sequence, null, null, null, null,
                ping.pingTimestamp != null ? ping.pingTimestamp : ping.sentAtMilliseconds);
    }

    private static LanPacket packet(
            String kind, String code, String group, String id, String name, long sequence,
            Long voiceSequence, Float level, byte[] audio, Boolean muted, Long pingTimestamp
    ) {
        return new LanPacket(kind, UUID.randomUUID().toString(), code, group, id, name, sequence,
                System.currentTimeMillis(), voiceSequence, level, audio, muted, pingTimestamp);
    }

    byte[] encode() throws JSONException {
        JSONObject json = new JSONObject();
        json.put("version", version);
        json.put("kind", kind);
        json.put("packetID", packetID);
        json.put("groupCode", groupCode);
        json.put("groupName", groupName);
        json.put("senderID", senderID);
        json.put("senderName", senderName);
        json.put("sequence", sequence);
        json.put("sentAtMilliseconds", sentAtMilliseconds);
        json.put("voiceSequence", voiceSequence == null ? JSONObject.NULL : voiceSequence);
        json.put("level", level == null ? JSONObject.NULL : level);
        json.put("audio", audio == null ? JSONObject.NULL : Base64.encodeToString(audio, Base64.NO_WRAP));
        json.put("muted", muted == null ? JSONObject.NULL : muted);
        json.put("pingTimestamp", pingTimestamp == null ? JSONObject.NULL : pingTimestamp);
        return json.toString().getBytes(StandardCharsets.UTF_8);
    }

    static LanPacket decode(byte[] bytes, int length) throws JSONException {
        JSONObject json = new JSONObject(new String(bytes, 0, length, StandardCharsets.UTF_8));
        if (json.getInt("version") != PROTOCOL_VERSION) throw new JSONException("Protocol mismatch");
        String audioText = json.isNull("audio") ? null : json.getString("audio");
        return new LanPacket(
                json.getString("kind"),
                json.getString("packetID"),
                json.getString("groupCode"),
                json.optString("groupName", "グループ"),
                json.getString("senderID"),
                json.optString("senderName", "ライダー"),
                json.optLong("sequence", 0),
                json.optLong("sentAtMilliseconds", System.currentTimeMillis()),
                json.isNull("voiceSequence") ? null : json.getLong("voiceSequence"),
                json.isNull("level") ? null : (float) json.getDouble("level"),
                audioText == null ? null : Base64.decode(audioText, Base64.DEFAULT),
                json.isNull("muted") ? null : json.getBoolean("muted"),
                json.isNull("pingTimestamp") ? null : json.getLong("pingTimestamp")
        );
    }
}
