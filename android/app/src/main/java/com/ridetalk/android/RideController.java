package com.ridetalk.android;

import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;

import java.io.Closeable;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.atomic.AtomicLong;

final class RideController implements Closeable {
    interface Listener {
        void onStatus(String status);
        void onPeersChanged(List<Peer> peers);
        void onHotspotStarted(HotspotController.HotspotInfo info);
        void onError(String message);
    }

    static final class Peer {
        final String id;
        final String name;
        final boolean remoteMuted;
        final boolean locallyMuted;
        final float volume;
        final long latencyMilliseconds;

        Peer(String id, String name, boolean remoteMuted, boolean locallyMuted, float volume, long latencyMilliseconds) {
            this.id = id;
            this.name = name;
            this.remoteMuted = remoteMuted;
            this.locallyMuted = locallyMuted;
            this.volume = volume;
            this.latencyMilliseconds = latencyMilliseconds;
        }
    }

    private static volatile RideController instance;

    static RideController get(Context context) {
        if (instance == null) {
            synchronized (RideController.class) {
                if (instance == null) instance = new RideController(context.getApplicationContext());
            }
        }
        return instance;
    }

    private final Context context;
    private final String localID;
    private final Map<String, MutablePeer> peers = new ConcurrentHashMap<>();
    private final AtomicLong packetSequence = new AtomicLong();
    private final AtomicLong voiceSequence = new AtomicLong();
    private final AtomicLong lastPeerNotificationAt = new AtomicLong();
    private volatile Listener listener;
    private volatile UdpRideTransport transport;
    private volatile RideAudioEngine audio;
    private volatile HotspotController hotspot;
    private volatile boolean running;
    private volatile boolean microphoneMuted;
    private volatile float masterVolume = 1f;
    private volatile String localName = "ライダー";
    private volatile String groupName = "ツーリンググループ";
    private volatile String groupCode = "000000";

    private RideController(Context context) {
        this.context = context;
        SharedPreferences preferences = context.getSharedPreferences("ridetalk", Context.MODE_PRIVATE);
        String stored = preferences.getString("peer_id", null);
        localID = stored == null ? UUID.randomUUID().toString() : stored;
        if (stored == null) preferences.edit().putString("peer_id", localID).apply();
    }

    void setListener(Listener listener) {
        this.listener = listener;
        notifyPeers();
    }

    void removeListener(Listener value) {
        if (listener == value) listener = null;
    }

    boolean isRunning() { return running; }
    boolean isMicrophoneMuted() { return microphoneMuted; }
    float masterVolume() { return masterVolume; }

    void startHost(String name, String groupName, String groupCode) {
        if (running) {
            notifyStatus("親機としてすでに通話中です");
            return;
        }
        if (hotspot != null) {
            notifyStatus("ローカルWi-Fi親機を準備中です");
            return;
        }
        configureIdentity(name, groupName, groupCode);
        notifyStatus("ローカルWi-Fi親機を準備しています");
        HotspotController nextHotspot = new HotspotController(context);
        hotspot = nextHotspot;
        nextHotspot.start(new HotspotController.Callback() {
            @Override public void onStarted(HotspotController.HotspotInfo info) {
                if (hotspot != nextHotspot) return;
                Listener activeListener = listener;
                if (activeListener != null) activeListener.onHotspotStarted(info);
                startRuntime(true);
            }

            @Override public void onFailed(String message) {
                if (hotspot != nextHotspot) return;
                stop();
                notifyError(message);
            }
        });
    }

    void startClient(String name, String groupName, String groupCode, String hostAddress) {
        if (running || hotspot != null) {
            notifyStatus("すでに通話中です。切り替える場合は先に停止してください");
            return;
        }
        configureIdentity(name, groupName, groupCode);
        startRuntime(false, hostAddress);
    }

    private void configureIdentity(String name, String group, String code) {
        localName = name.trim().isEmpty() ? "ライダー" : name.trim();
        groupName = group.trim().isEmpty() ? "ツーリンググループ" : group.trim();
        String digits = code.replaceAll("[^0-9]", "");
        groupCode = digits.length() == 6 ? digits : "000000";
    }

    private void startRuntime(boolean hostMode) {
        startRuntime(hostMode, "");
    }

    private void startRuntime(boolean hostMode, String hostAddress) {
        try {
            peers.clear();
            context.startForegroundService(new Intent(context, RideForegroundService.class));
            UdpRideTransport nextTransport = new UdpRideTransport(
                    context, hostMode, groupCode, groupName, localID, localName,
                    hostAddress,
                    new UdpRideTransport.Listener() {
                        @Override public void onPacket(LanPacket packet) { handlePacket(packet); }
                        @Override public void onPeerLost(String peerID) { handlePeerLost(peerID); }
                        @Override public void onStatus(String status) { notifyStatus(status); }
                        @Override public void onError(String message, Throwable error) {
                            notifyError(error == null ? message : message + ": " + describeError(error));
                        }
                    }
            );
            nextTransport.start();
            transport = nextTransport;

            RideAudioEngine nextAudio = new RideAudioEngine(context);
            nextAudio.setMicrophoneMuted(microphoneMuted);
            nextAudio.setMasterVolume(masterVolume);
            audio = nextAudio;
            running = true;
            nextAudio.start(new RideAudioEngine.CaptureListener() {
                @Override public void onFrame(byte[] opus, float level) {
                    UdpRideTransport active = transport;
                    if (active == null) return;
                    active.send(LanPacket.voice(
                            groupCode, groupName, localID, localName,
                            packetSequence.incrementAndGet(),
                            voiceSequence.incrementAndGet() & 0xffffffffL,
                            level, opus
                    ));
                }

                @Override public void onError(String message, Throwable error) {
                    new android.os.Handler(android.os.Looper.getMainLooper()).post(() -> {
                        if (audio != nextAudio) return;
                        stop();
                        notifyError(message);
                    });
                }
            });
            if (!running || audio != nextAudio) return;
            notifyStatus(hostMode ? "親機として通話中" : "親機を探索して通話を開始しています");
        } catch (Exception | LinkageError error) {
            String message = "通話を開始できません: " + describeError(error);
            stop();
            notifyError(message);
        }
    }

    private void handlePacket(LanPacket packet) {
        if (localID.equalsIgnoreCase(packet.senderID)) return;
        if ("leaving".equals(packet.kind)) {
            peers.remove(packet.senderID);
            RideAudioEngine activeAudio = audio;
            if (activeAudio != null) activeAudio.removePeer(packet.senderID);
            notifyPeers();
            return;
        }

        MutablePeer existing = peers.get(packet.senderID);
        boolean isNewPeer = existing == null;
        MutablePeer peer = isNewPeer
                ? peers.computeIfAbsent(packet.senderID, id -> new MutablePeer(id, packet.senderName))
                : existing;
        peer.name = packet.senderName;
        peer.lastSeen = System.currentTimeMillis();
        peer.latencyMilliseconds = Math.max(0, peer.lastSeen - packet.sentAtMilliseconds);

        boolean stateChanged = isNewPeer;
        if ("voice".equals(packet.kind) && packet.audio != null && packet.voiceSequence != null) {
            RideAudioEngine activeAudio = audio;
            if (activeAudio != null && !peer.locallyMuted) {
                activeAudio.play(packet.senderID, packet.voiceSequence, packet.audio);
            }
        } else if ("mute".equals(packet.kind)) {
            boolean nextMuted = Boolean.TRUE.equals(packet.muted);
            stateChanged = stateChanged || peer.remoteMuted != nextMuted;
            peer.remoteMuted = nextMuted;
        } else if ("ping".equals(packet.kind)) {
            UdpRideTransport active = transport;
            if (active != null) {
                active.send(LanPacket.pong(packet, localID, localName, packetSequence.incrementAndGet()));
            }
        }
        long now = System.currentTimeMillis();
        if (stateChanged || now - lastPeerNotificationAt.get() >= 1000) {
            lastPeerNotificationAt.set(now);
            notifyPeers();
        }
    }

    private void handlePeerLost(String peerID) {
        MutablePeer removed = peers.remove(peerID);
        RideAudioEngine activeAudio = audio;
        if (activeAudio != null) activeAudio.removePeer(peerID);
        if (removed != null) notifyPeers();
    }

    void setMasterVolume(float volume) {
        masterVolume = Math.max(0f, Math.min(1f, volume));
        RideAudioEngine active = audio;
        if (active != null) active.setMasterVolume(masterVolume);
    }

    boolean selectAudioOutput(int deviceID) {
        RideAudioEngine active = audio;
        return active != null && active.selectOutput(deviceID);
    }

    void setPeerVolume(String peerID, float volume) {
        MutablePeer peer = peers.get(peerID);
        if (peer == null) return;
        peer.volume = Math.max(0f, Math.min(1f, volume));
        RideAudioEngine active = audio;
        if (active != null) active.setPeerVolume(peerID, peer.locallyMuted ? 0f : peer.volume);
    }

    void setPeerMuted(String peerID, boolean muted) {
        MutablePeer peer = peers.get(peerID);
        if (peer == null) return;
        peer.locallyMuted = muted;
        RideAudioEngine active = audio;
        if (active != null) active.setPeerVolume(peerID, muted ? 0f : peer.volume);
        notifyPeers();
    }

    void setMicrophoneMuted(boolean muted) {
        microphoneMuted = muted;
        RideAudioEngine active = audio;
        if (active != null) active.setMicrophoneMuted(muted);
        UdpRideTransport activeTransport = transport;
        if (activeTransport != null) {
            activeTransport.send(LanPacket.mute(
                    groupCode, groupName, localID, localName,
                    packetSequence.incrementAndGet(), muted
            ));
        }
    }

    List<Peer> peerSnapshot() {
        List<Peer> result = new ArrayList<>();
        for (MutablePeer peer : peers.values()) {
            result.add(new Peer(peer.id, peer.name, peer.remoteMuted, peer.locallyMuted,
                    peer.volume, peer.latencyMilliseconds));
        }
        result.sort(Comparator.comparing(value -> value.id));
        return result;
    }

    void stop() {
        running = false;
        UdpRideTransport activeTransport = transport;
        transport = null;
        RideAudioEngine activeAudio = audio;
        audio = null;
        if (activeAudio != null) activeAudio.close();
        if (activeTransport != null) {
            activeTransport.closeGracefully(LanPacket.leaving(
                    groupCode, groupName, localID, localName, packetSequence.incrementAndGet()
            ));
        }
        HotspotController activeHotspot = hotspot;
        if (activeHotspot != null) activeHotspot.close();
        hotspot = null;
        peers.clear();
        running = false;
        context.stopService(new Intent(context, RideForegroundService.class));
        notifyPeers();
        notifyStatus("通話を停止しました");
    }

    private void notifyStatus(String status) {
        Listener active = listener;
        if (active != null) active.onStatus(status);
    }

    private void notifyError(String message) {
        Listener active = listener;
        if (active != null) active.onError(message);
    }

    private static String describeError(Throwable error) {
        String message = error.getMessage();
        return message == null || message.isEmpty()
                ? error.getClass().getSimpleName()
                : error.getClass().getSimpleName() + ": " + message;
    }

    private void notifyPeers() {
        Listener active = listener;
        if (active != null) active.onPeersChanged(peerSnapshot());
    }

    @Override public void close() { stop(); }

    private static final class MutablePeer {
        final String id;
        volatile String name;
        volatile boolean remoteMuted;
        volatile boolean locallyMuted;
        volatile float volume = 1f;
        volatile long latencyMilliseconds;
        volatile long lastSeen;

        MutablePeer(String id, String name) {
            this.id = id;
            this.name = name;
        }
    }
}
