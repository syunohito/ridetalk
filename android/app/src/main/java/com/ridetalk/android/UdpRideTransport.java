package com.ridetalk.android;

import android.content.Context;
import android.net.DhcpInfo;
import android.net.nsd.NsdManager;
import android.net.nsd.NsdServiceInfo;
import android.net.wifi.WifiManager;
import android.os.SystemClock;

import java.io.Closeable;
import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.PortUnreachableException;
import java.net.SocketAddress;
import java.util.ArrayList;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.Executors;
import java.util.concurrent.RejectedExecutionException;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;

final class UdpRideTransport implements Closeable {
    interface Listener {
        void onPacket(LanPacket packet);
        void onPeerLost(String peerID);
        void onStatus(String status);
        void onError(String message, Throwable error);
    }

    private static final int MAX_DATAGRAM = 1400;
    private static final int MAX_REMOTE_PEERS = 5;
    private static final long DEFAULT_PEER_TIMEOUT_MILLIS = 7000;
    private static final long DEFAULT_PRUNE_INTERVAL_MILLIS = 2000;
    private static final int MAX_PENDING_VOICE_SENDS = 4;

    private final Context context;
    private final boolean hostMode;
    private final String groupCode;
    private final String groupName;
    private final String localID;
    private final String localName;
    private final String configuredHost;
    private final Listener listener;
    private final long peerTimeoutMillis;
    private final long pruneIntervalMillis;
    private final ScheduledExecutorService scheduler = Executors.newSingleThreadScheduledExecutor();
    private final Map<String, ClientRecord> clients = new ConcurrentHashMap<>();
    private final Map<String, Long> peerLastSeen = new ConcurrentHashMap<>();
    private final NsdManager nsdManager;
    private final WifiManager.MulticastLock multicastLock;
    private final Object sendLock = new Object();
    private final Object peerLock = new Object();
    private final AtomicInteger pendingVoiceSends = new AtomicInteger();

    private volatile boolean running;
    private volatile DatagramSocket socket;
    private volatile InetSocketAddress hostAddress;
    private volatile NsdManager.DiscoveryListener discoveryListener;
    private volatile NsdManager.RegistrationListener registrationListener;
    private volatile boolean reportedGroupMismatch;
    private volatile long lastRelayErrorAt;
    private volatile long lastReceiveErrorAt;
    private volatile boolean waitingForHost = true;

    UdpRideTransport(
            Context context,
            boolean hostMode,
            String groupCode,
            String groupName,
            String localID,
            String localName,
            String configuredHost,
            Listener listener
    ) {
        this(context, hostMode, groupCode, groupName, localID, localName, configuredHost, listener,
                DEFAULT_PEER_TIMEOUT_MILLIS, DEFAULT_PRUNE_INTERVAL_MILLIS);
    }

    UdpRideTransport(
            Context context,
            boolean hostMode,
            String groupCode,
            String groupName,
            String localID,
            String localName,
            String configuredHost,
            Listener listener,
            long peerTimeoutMillis,
            long pruneIntervalMillis
    ) {
        this.context = context.getApplicationContext();
        this.hostMode = hostMode;
        this.groupCode = groupCode;
        this.groupName = groupName;
        this.localID = localID;
        this.localName = localName;
        this.configuredHost = configuredHost == null ? "" : configuredHost.trim();
        this.listener = listener;
        this.peerTimeoutMillis = Math.max(1, peerTimeoutMillis);
        this.pruneIntervalMillis = Math.max(1, pruneIntervalMillis);
        this.nsdManager = (NsdManager) this.context.getSystemService(Context.NSD_SERVICE);
        WifiManager wifi = (WifiManager) this.context.getSystemService(Context.WIFI_SERVICE);
        multicastLock = wifi.createMulticastLock("RideTalkBonjour");
        multicastLock.setReferenceCounted(false);
    }

    void start() {
        if (running) return;
        running = true;
        multicastLock.acquire();
        executeNetwork(() -> {
            if (!running) return;
            try {
                if (hostMode) {
                    DatagramSocket server = new DatagramSocket(null);
                    server.setReuseAddress(true);
                    server.bind(new InetSocketAddress(LanPacket.PORT));
                    socket = server;
                    startReceiveLoop(server);
                    registerService();
                    listener.onStatus("ローカル親機を開始しました");
                } else if (!configuredHost.isEmpty()) {
                    connectClient(InetAddress.getByName(configuredHost), LanPacket.PORT);
                } else {
                    discoverHost();
                }
            } catch (Exception error) {
                if (running) listener.onError("端末間通信を開始できません", error);
            }
        });
        if (!hostMode) listener.onStatus(configuredHost.isEmpty()
                ? "Android親機を自動探索しています"
                : "親機へ接続しています: " + configuredHost);
        scheduler.scheduleWithFixedDelay(this::sendHello, 0, 2, TimeUnit.SECONDS);
        scheduler.scheduleWithFixedDelay(
                this::prunePeers,
                pruneIntervalMillis,
                pruneIntervalMillis,
                TimeUnit.MILLISECONDS
        );
    }

    void send(LanPacket packet) {
        if (!running) return;
        try {
            byte[] data = packet.encode();
            if (data.length > MAX_DATAGRAM) {
                listener.onError("音声パケットが大きすぎます", null);
                return;
            }
            if ("voice".equals(packet.kind)) {
                int pending = pendingVoiceSends.incrementAndGet();
                if (pending > MAX_PENDING_VOICE_SENDS) {
                    pendingVoiceSends.decrementAndGet();
                    return;
                }
                boolean accepted = executeNetwork(() -> {
                    try {
                        sendEncoded(data);
                    } finally {
                        pendingVoiceSends.decrementAndGet();
                    }
                });
                if (!accepted) pendingVoiceSends.decrementAndGet();
            } else {
                executeNetwork(() -> sendEncoded(data));
            }
        } catch (Exception error) {
            if (running) listener.onError("送信に失敗しました", error);
        }
    }

    private void sendEncoded(byte[] data) {
        if (!running) return;
        try {
            if (hostMode) {
                broadcast(data, null);
            } else {
                DatagramSocket activeSocket = socket;
                InetSocketAddress target = hostAddress;
                if (activeSocket != null && target != null) {
                    sendDatagram(activeSocket, data, data.length, target);
                }
            }
        } catch (Exception error) {
            if (isTemporarilyUnavailableHost(error)) return;
            if (running) listener.onError("送信に失敗しました", error);
        }
    }

    private void startReceiveLoop(DatagramSocket activeSocket) {
        Thread thread = new Thread(() -> {
            byte[] buffer = new byte[MAX_DATAGRAM];
            while (running && !activeSocket.isClosed()) {
                try {
                    DatagramPacket datagram = new DatagramPacket(buffer, buffer.length);
                    activeSocket.receive(datagram);
                    LanPacket packet = LanPacket.decode(datagram.getData(), datagram.getLength());
                    if (!groupCode.equals(packet.groupCode)) {
                        if (!reportedGroupMismatch) {
                            reportedGroupMismatch = true;
                            listener.onStatus("端末を検出しましたが参加コードが一致しません");
                        }
                        continue;
                    }
                    if (localID.equalsIgnoreCase(packet.senderID)) continue;
                    if (!hostMode && waitingForHost) {
                        waitingForHost = false;
                        listener.onStatus("親機の応答を確認しました");
                    }

                    long now = SystemClock.elapsedRealtime();
                    SocketAddress source = datagram.getSocketAddress();
                    boolean isNewClient = false;
                    int participantCount = 0;
                    synchronized (peerLock) {
                        if (hostMode) {
                            ClientRecord existing = clients.get(packet.senderID);
                            boolean leaving = "leaving".equals(packet.kind);
                            if (existing == null && !leaving && clients.size() >= MAX_REMOTE_PEERS) continue;
                            isNewClient = existing == null && !leaving;
                            if (leaving) clients.remove(packet.senderID);
                            else clients.put(packet.senderID, new ClientRecord(source, now));
                            participantCount = clients.size() + 1;
                        }
                        if ("leaving".equals(packet.kind)) peerLastSeen.remove(packet.senderID);
                        else peerLastSeen.put(packet.senderID, now);
                    }
                    if (hostMode) {
                        broadcast(datagram.getData(), datagram.getLength(), source);
                        if (isNewClient) {
                            sendTo(LanPacket.hello(groupCode, groupName, localID, localName), source);
                            listener.onStatus("接続: " + packet.senderName + "（" + participantCount + "人）");
                        }
                    }
                    listener.onPacket(packet);
                } catch (Exception error) {
                    if (running) reportReceiveError(error);
                }
            }
        }, hostMode ? "RideTalk-UDP-Host" : "RideTalk-UDP-Client");
        thread.setPriority(Thread.MAX_PRIORITY);
        thread.start();
    }

    private void connectClient(InetAddress address, int port) {
        if (!running || socket != null) return;
        try {
            hostAddress = new InetSocketAddress(address, port > 0 ? port : LanPacket.PORT);
            DatagramSocket client = new DatagramSocket();
            client.connect(hostAddress);
            socket = client;
            startReceiveLoop(client);
            listener.onStatus("親機の応答を待っています: " + address.getHostAddress());
            sendHello();
            stopDiscovery();
        } catch (Exception error) {
            listener.onError("親機へ接続できません", error);
        }
    }

    private void sendHello() {
        if (!running) return;
        send(LanPacket.hello(groupCode, groupName, localID, localName));
    }

    private void sendTo(LanPacket packet, SocketAddress address) {
        try {
            byte[] data = packet.encode();
            DatagramSocket activeSocket = socket;
            if (activeSocket != null) {
                sendDatagram(activeSocket, data, data.length, address);
            }
        } catch (Exception error) {
            if (running) listener.onError("参加端末への応答に失敗しました", error);
        }
    }

    private void broadcast(byte[] data, SocketAddress excluded) {
        broadcast(data, data.length, excluded);
    }

    private void broadcast(byte[] data, int length, SocketAddress excluded) {
        DatagramSocket activeSocket = socket;
        if (activeSocket == null) return;
        for (ClientRecord client : new ArrayList<>(clients.values())) {
            SocketAddress address = client.address;
            if (address.equals(excluded)) continue;
            try {
                sendDatagram(activeSocket, data, length, address);
            } catch (Exception error) {
                if (running) reportRelayError(error);
            }
        }
    }

    private void sendDatagram(
            DatagramSocket activeSocket,
            byte[] data,
            int length,
            SocketAddress address
    ) throws Exception {
        synchronized (sendLock) {
            activeSocket.send(new DatagramPacket(data, length, address));
        }
    }

    private void reportRelayError(Exception error) {
        long now = System.currentTimeMillis();
        if (now - lastRelayErrorAt < 2000) return;
        lastRelayErrorAt = now;
        String detail = error.getMessage();
        if (detail == null || detail.isEmpty()) detail = error.getClass().getSimpleName();
        listener.onError("音声中継に失敗しました（" + detail + "）", null);
    }

    private void reportReceiveError(Exception error) {
        if (isTemporarilyUnavailableHost(error)) return;
        long now = System.currentTimeMillis();
        if (now - lastReceiveErrorAt < 5000) return;
        lastReceiveErrorAt = now;
        String detail = error.getMessage();
        if (detail == null || detail.isEmpty()) detail = error.getClass().getSimpleName();
        listener.onError("受信に失敗しました（" + detail + "）", null);
    }

    private boolean isTemporarilyUnavailableHost(Exception error) {
        if (hostMode || !(error instanceof PortUnreachableException)) return false;
        // A connected UDP socket can report ICMP port-unreachable while the
        // host is still starting. Keep the periodic hello retry alive.
        if (running && !waitingForHost) {
            waitingForHost = true;
            listener.onStatus("親機の応答がありません。再接続を待っています");
        }
        return true;
    }

    private void prunePeers() {
        long cutoff = SystemClock.elapsedRealtime() - peerTimeoutMillis;
        ArrayList<String> expired = new ArrayList<>();
        synchronized (peerLock) {
            for (Map.Entry<String, Long> entry : peerLastSeen.entrySet()) {
                Long seen = entry.getValue();
                if (seen != null && seen < cutoff) expired.add(entry.getKey());
            }
            for (String peerID : expired) {
                peerLastSeen.remove(peerID);
                clients.remove(peerID);
            }
        }
        for (String peerID : expired) listener.onPeerLost(peerID);
    }

    static String currentGateway(Context context) {
        try {
            WifiManager wifi = (WifiManager) context.getApplicationContext()
                    .getSystemService(Context.WIFI_SERVICE);
            DhcpInfo info = wifi.getDhcpInfo();
            int gateway = info == null ? 0 : info.gateway;
            if (gateway == 0) return "";
            return (gateway & 0xff) + "."
                    + ((gateway >> 8) & 0xff) + "."
                    + ((gateway >> 16) & 0xff) + "."
                    + ((gateway >> 24) & 0xff);
        } catch (Exception ignored) {
            return "";
        }
    }

    private void registerService() {
        NsdServiceInfo service = new NsdServiceInfo();
        service.setServiceName("RideTalk-" + groupCode);
        service.setServiceType(LanPacket.SERVICE_TYPE);
        service.setPort(LanPacket.PORT);
        registrationListener = new NsdManager.RegistrationListener() {
            @Override public void onServiceRegistered(NsdServiceInfo info) {
                listener.onStatus("親機を公開中: " + info.getServiceName());
            }
            @Override public void onRegistrationFailed(NsdServiceInfo info, int code) {
                listener.onError("親機の自動検出を開始できません: " + code, null);
            }
            @Override public void onServiceUnregistered(NsdServiceInfo info) {}
            @Override public void onUnregistrationFailed(NsdServiceInfo info, int code) {}
        };
        nsdManager.registerService(service, NsdManager.PROTOCOL_DNS_SD, registrationListener);
    }

    private void discoverHost() {
        discoveryListener = new NsdManager.DiscoveryListener() {
            @Override public void onDiscoveryStarted(String type) {}
            @Override public void onDiscoveryStopped(String type) {}
            @Override public void onStartDiscoveryFailed(String type, int code) {
                listener.onError("親機探索を開始できません: " + code, null);
            }
            @Override public void onStopDiscoveryFailed(String type, int code) {}
            @Override public void onServiceLost(NsdServiceInfo info) {}
            @Override public void onServiceFound(NsdServiceInfo info) {
                if (!info.getServiceName().startsWith("RideTalk-" + groupCode)) return;
                nsdManager.resolveService(info, new NsdManager.ResolveListener() {
                    @Override public void onResolveFailed(NsdServiceInfo serviceInfo, int code) {
                        listener.onError("親機アドレスを取得できません: " + code, null);
                    }
                    @Override public void onServiceResolved(NsdServiceInfo resolved) {
                        executeNetwork(() -> connectClient(resolved.getHost(), resolved.getPort()));
                    }
                });
            }
        };
        nsdManager.discoverServices(LanPacket.SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, discoveryListener);
    }

    private void stopDiscovery() {
        NsdManager.DiscoveryListener listenerToStop = discoveryListener;
        discoveryListener = null;
        if (listenerToStop != null) {
            try { nsdManager.stopServiceDiscovery(listenerToStop); } catch (Exception ignored) {}
        }
    }

    private boolean executeNetwork(Runnable work) {
        if (!running) return false;
        try {
            scheduler.execute(work);
            return true;
        } catch (RejectedExecutionException ignored) {
            // The call was stopped while an asynchronous NSD callback was arriving.
            return false;
        }
    }

    void closeGracefully(LanPacket finalPacket) {
        if (!running || finalPacket == null) {
            close();
            return;
        }
        CountDownLatch sent = new CountDownLatch(1);
        try {
            byte[] data = finalPacket.encode();
            boolean accepted = executeNetwork(() -> {
                try {
                    sendEncoded(data);
                } finally {
                    sent.countDown();
                }
            });
            if (!accepted) sent.countDown();
            try {
                sent.await(300, TimeUnit.MILLISECONDS);
            } catch (InterruptedException ignored) {
                Thread.currentThread().interrupt();
            }
        } catch (Exception error) {
            if (running) listener.onError("退出通知を送信できません", error);
        } finally {
            close();
        }
    }

    @Override public void close() {
        running = false;
        scheduler.shutdownNow();
        stopDiscovery();
        if (registrationListener != null) {
            try { nsdManager.unregisterService(registrationListener); } catch (Exception ignored) {}
            registrationListener = null;
        }
        DatagramSocket activeSocket = socket;
        socket = null;
        if (activeSocket != null) activeSocket.close();
        synchronized (peerLock) {
            clients.clear();
            peerLastSeen.clear();
        }
        if (multicastLock.isHeld()) multicastLock.release();
    }

    private static final class ClientRecord {
        final SocketAddress address;
        final long lastSeen;

        ClientRecord(SocketAddress address, long lastSeen) {
            this.address = address;
            this.lastSeen = lastSeen;
        }
    }
}
