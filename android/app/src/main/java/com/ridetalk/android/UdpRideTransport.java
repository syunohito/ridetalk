package com.ridetalk.android;

import android.content.Context;
import android.net.DhcpInfo;
import android.net.nsd.NsdManager;
import android.net.nsd.NsdServiceInfo;
import android.net.wifi.WifiManager;

import java.io.Closeable;
import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.SocketAddress;
import java.util.ArrayList;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.Executors;
import java.util.concurrent.RejectedExecutionException;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.TimeUnit;

final class UdpRideTransport implements Closeable {
    interface Listener {
        void onPacket(LanPacket packet);
        void onStatus(String status);
        void onError(String message, Throwable error);
    }

    private static final int MAX_DATAGRAM = 1400;
    private static final int MAX_REMOTE_PEERS = 5;

    private final Context context;
    private final boolean hostMode;
    private final String groupCode;
    private final String groupName;
    private final String localID;
    private final String localName;
    private final String configuredHost;
    private final Listener listener;
    private final ScheduledExecutorService scheduler = Executors.newSingleThreadScheduledExecutor();
    private final Map<SocketAddress, ClientRecord> clients = new ConcurrentHashMap<>();
    private final NsdManager nsdManager;
    private final WifiManager.MulticastLock multicastLock;
    private final Object sendLock = new Object();

    private volatile boolean running;
    private volatile DatagramSocket socket;
    private volatile InetSocketAddress hostAddress;
    private volatile NsdManager.DiscoveryListener discoveryListener;
    private volatile NsdManager.RegistrationListener registrationListener;
    private volatile boolean reportedGroupMismatch;
    private volatile long lastRelayErrorAt;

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
        this.context = context.getApplicationContext();
        this.hostMode = hostMode;
        this.groupCode = groupCode;
        this.groupName = groupName;
        this.localID = localID;
        this.localName = localName;
        this.configuredHost = configuredHost == null ? "" : configuredHost.trim();
        this.listener = listener;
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
        scheduler.scheduleAtFixedRate(this::sendHello, 0, 2, TimeUnit.SECONDS);
        scheduler.scheduleAtFixedRate(this::pruneClients, 2, 2, TimeUnit.SECONDS);
    }

    void send(LanPacket packet) {
        if (!running) return;
        try {
            byte[] data = packet.encode();
            if (data.length > MAX_DATAGRAM) {
                listener.onError("音声パケットが大きすぎます", null);
                return;
            }
            executeNetwork(() -> sendEncoded(data));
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
                    if (localID.equals(packet.senderID)) continue;

                    if (hostMode) {
                        SocketAddress source = datagram.getSocketAddress();
                        ClientRecord existing = clients.get(source);
                        if (existing == null && clients.size() >= MAX_REMOTE_PEERS) continue;
                        clients.put(source, new ClientRecord(packet.senderID, System.currentTimeMillis()));
                        broadcast(datagram.getData(), datagram.getLength(), source);
                        if (existing == null) {
                            sendTo(LanPacket.hello(groupCode, groupName, localID, localName), source);
                            listener.onStatus("接続: " + packet.senderName + "（" + (clients.size() + 1) + "人）");
                        }
                    }
                    listener.onPacket(packet);
                } catch (Exception error) {
                    if (running) listener.onError("受信に失敗しました", error);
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
            listener.onStatus("親機へ接続しました: " + address.getHostAddress());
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
        for (SocketAddress address : new ArrayList<>(clients.keySet())) {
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

    private void pruneClients() {
        if (!hostMode) return;
        long cutoff = System.currentTimeMillis() - 7000;
        clients.entrySet().removeIf(entry -> entry.getValue().lastSeen < cutoff);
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
                if (!info.getServiceName().equals("RideTalk-" + groupCode)) return;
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

    private void executeNetwork(Runnable work) {
        if (!running) return;
        try {
            scheduler.execute(work);
        } catch (RejectedExecutionException ignored) {
            // The call was stopped while an asynchronous NSD callback was arriving.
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
        clients.clear();
        if (multicastLock.isHeld()) multicastLock.release();
    }

    private static final class ClientRecord {
        final String peerID;
        final long lastSeen;

        ClientRecord(String peerID, long lastSeen) {
            this.peerID = peerID;
            this.lastSeen = lastSeen;
        }
    }
}
