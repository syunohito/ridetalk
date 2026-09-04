package com.ridetalk.android;

import android.content.Context;
import android.net.nsd.NsdManager;
import android.net.nsd.NsdServiceInfo;
import android.net.wifi.WifiManager;

import java.io.Closeable;
import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.SocketAddress;
import java.net.SocketException;
import java.util.ArrayList;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.Executors;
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
    private final Listener listener;
    private final ScheduledExecutorService scheduler = Executors.newScheduledThreadPool(2);
    private final Map<SocketAddress, ClientRecord> clients = new ConcurrentHashMap<>();
    private final NsdManager nsdManager;
    private final WifiManager.MulticastLock multicastLock;

    private volatile boolean running;
    private volatile DatagramSocket socket;
    private volatile InetSocketAddress hostAddress;
    private volatile NsdManager.DiscoveryListener discoveryListener;
    private volatile NsdManager.RegistrationListener registrationListener;

    UdpRideTransport(
            Context context,
            boolean hostMode,
            String groupCode,
            String groupName,
            String localID,
            String localName,
            Listener listener
    ) {
        this.context = context.getApplicationContext();
        this.hostMode = hostMode;
        this.groupCode = groupCode;
        this.groupName = groupName;
        this.localID = localID;
        this.localName = localName;
        this.listener = listener;
        this.nsdManager = (NsdManager) this.context.getSystemService(Context.NSD_SERVICE);
        WifiManager wifi = (WifiManager) this.context.getSystemService(Context.WIFI_SERVICE);
        multicastLock = wifi.createMulticastLock("RideTalkBonjour");
        multicastLock.setReferenceCounted(false);
    }

    void start() throws SocketException {
        if (running) return;
        running = true;
        multicastLock.acquire();
        if (hostMode) {
            DatagramSocket server = new DatagramSocket(null);
            server.setReuseAddress(true);
            server.bind(new InetSocketAddress(LanPacket.PORT));
            socket = server;
            startReceiveLoop(server);
            registerService();
            listener.onStatus("ローカル親機を開始しました");
        } else {
            discoverHost();
            listener.onStatus("Android親機を探索しています");
        }
        scheduler.scheduleAtFixedRate(this::sendHello, 0, 2, TimeUnit.SECONDS);
        scheduler.scheduleAtFixedRate(this::pruneClients, 2, 2, TimeUnit.SECONDS);
    }

    void send(LanPacket packet) {
        try {
            byte[] data = packet.encode();
            if (data.length > MAX_DATAGRAM) {
                listener.onError("音声パケットが大きすぎます", null);
                return;
            }
            if (hostMode) {
                broadcast(data, null);
            } else {
                DatagramSocket activeSocket = socket;
                InetSocketAddress target = hostAddress;
                if (activeSocket != null && target != null) {
                    activeSocket.send(new DatagramPacket(data, data.length, target));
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
                    if (!groupCode.equals(packet.groupCode) || localID.equals(packet.senderID)) continue;

                    if (hostMode) {
                        SocketAddress source = datagram.getSocketAddress();
                        ClientRecord existing = clients.get(source);
                        if (existing == null && clients.size() >= MAX_REMOTE_PEERS) continue;
                        clients.put(source, new ClientRecord(packet.senderID, System.currentTimeMillis()));
                        broadcast(datagram.getData(), datagram.getLength(), source);
                        if (existing == null) sendTo(LanPacket.hello(groupCode, groupName, localID, localName), source);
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
                activeSocket.send(new DatagramPacket(data, data.length, address));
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
                activeSocket.send(new DatagramPacket(data, length, address));
            } catch (Exception error) {
                if (running) listener.onError("音声中継に失敗しました", error);
            }
        }
    }

    private void pruneClients() {
        if (!hostMode) return;
        long cutoff = System.currentTimeMillis() - 7000;
        clients.entrySet().removeIf(entry -> entry.getValue().lastSeen < cutoff);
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
                        connectClient(resolved.getHost(), resolved.getPort());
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
