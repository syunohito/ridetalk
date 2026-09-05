package com.ridetalk.android;

import android.content.Context;
import android.net.wifi.SoftApConfiguration;
import android.net.wifi.WifiManager;
import android.os.Handler;
import android.os.Looper;

import java.io.Closeable;
import java.net.Inet4Address;
import java.net.InetAddress;
import java.net.NetworkInterface;
import java.util.Collections;

final class HotspotController implements Closeable {
    interface Callback {
        void onStarted(HotspotInfo info);
        void onFailed(String message);
    }

    static final class HotspotInfo {
        final String ssid;
        final String passphrase;
        final String hostAddress;

        HotspotInfo(String ssid, String passphrase, String hostAddress) {
            this.ssid = ssid;
            this.passphrase = passphrase;
            this.hostAddress = hostAddress;
        }

        String wifiQrPayload() {
            return "WIFI:T:WPA;S:" + escape(ssid) + ";P:" + escape(passphrase) + ";;";
        }

        private static String escape(String value) {
            return value.replace("\\", "\\\\").replace(";", "\\;").replace(",", "\\,").replace(":", "\\:");
        }
    }

    private final WifiManager wifiManager;
    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private volatile WifiManager.LocalOnlyHotspotReservation reservation;
    private volatile Runnable pendingStartedCallback;
    private volatile boolean closed;

    HotspotController(Context context) {
        wifiManager = (WifiManager) context.getApplicationContext().getSystemService(Context.WIFI_SERVICE);
    }

    void start(Callback callback) {
        closed = false;
        if (reservation != null) {
            callback.onFailed("親機はすでに動作しています");
            return;
        }
        try {
            wifiManager.startLocalOnlyHotspot(new WifiManager.LocalOnlyHotspotCallback() {
                @Override public void onStarted(WifiManager.LocalOnlyHotspotReservation value) {
                    if (closed) {
                        value.close();
                        return;
                    }
                    reservation = value;
                    SoftApConfiguration config = value.getSoftApConfiguration();
                    pendingStartedCallback = () -> {
                        pendingStartedCallback = null;
                        if (closed || reservation != value) return;
                        callback.onStarted(new HotspotInfo(
                                config.getSsid() == null ? "RideTalk" : config.getSsid(),
                                config.getPassphrase() == null ? "" : config.getPassphrase(),
                                findHotspotAddress()
                        ));
                    };
                    mainHandler.postDelayed(pendingStartedCallback, 1200);
                }

                @Override public void onStopped() {
                    cancelPendingStartedCallback();
                    reservation = null;
                    if (!closed) callback.onFailed("親機のローカルWi-Fiが停止したため、通話を終了しました。再度開始してください");
                }

                @Override public void onFailed(int reason) {
                    cancelPendingStartedCallback();
                    reservation = null;
                    if (!closed) callback.onFailed("ローカルWi-Fiを開始できません（" + reason + "）");
                }
            }, mainHandler);
        } catch (SecurityException error) {
            callback.onFailed("付近のデバイス権限がありません。Android設定でRideTalkに許可してください");
        } catch (Exception error) {
            callback.onFailed("ローカルWi-Fiを開始できません: " + error.getMessage());
        }
    }

    private static String findHotspotAddress() {
        try {
            for (NetworkInterface network : Collections.list(NetworkInterface.getNetworkInterfaces())) {
                if (!network.isUp() || network.isLoopback()) continue;
                String name = network.getName().toLowerCase();
                if (!(name.contains("wlan") || name.contains("ap") || name.contains("swlan"))) continue;
                for (InetAddress address : Collections.list(network.getInetAddresses())) {
                    if (address instanceof Inet4Address && address.isSiteLocalAddress()) {
                        return address.getHostAddress();
                    }
                }
            }
        } catch (Exception ignored) {}
        return "自動検出を使用";
    }

    @Override public void close() {
        closed = true;
        cancelPendingStartedCallback();
        WifiManager.LocalOnlyHotspotReservation active = reservation;
        reservation = null;
        if (active != null) active.close();
    }

    private void cancelPendingStartedCallback() {
        Runnable pending = pendingStartedCallback;
        pendingStartedCallback = null;
        if (pending != null) mainHandler.removeCallbacks(pending);
    }
}
