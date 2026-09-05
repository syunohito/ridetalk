package com.ridetalk.android;

import android.Manifest;
import android.app.Activity;
import android.content.Context;
import android.content.SharedPreferences;
import android.content.pm.PackageManager;
import android.graphics.Color;
import android.os.Build;
import android.os.Bundle;
import android.util.Base64;
import android.view.Gravity;
import android.view.View;
import android.view.WindowInsets;
import android.widget.Button;
import android.widget.EditText;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.SeekBar;
import android.widget.TextView;
import android.widget.Toast;
import android.widget.ToggleButton;

import org.json.JSONObject;

import java.nio.charset.StandardCharsets;
import java.security.SecureRandom;
import java.util.ArrayList;
import java.util.List;

public final class MainActivity extends Activity implements RideController.Listener {
    private static final int PERMISSION_REQUEST = 7001;
    private static final int MINT = Color.rgb(100, 230, 196);
    private static final int CYAN = Color.rgb(80, 205, 235);
    private static final int TEXT = Color.rgb(238, 246, 248);
    private static final int SECONDARY = Color.rgb(160, 178, 184);
    private static final int CARD = Color.rgb(18, 37, 47);

    private final SecureRandom random = new SecureRandom();
    private RideController controller;
    private SharedPreferences preferences;
    private EditText nameField;
    private EditText groupNameField;
    private EditText codeField;
    private EditText hostField;
    private TextView statusView;
    private TextView participantsView;
    private TextView hotspotView;
    private ImageView groupQrView;
    private ImageView wifiQrView;
    private LinearLayout peerContainer;
    private Runnable pendingPermissionAction;

    @Override protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        preferences = getSharedPreferences("ridetalk", Context.MODE_PRIVATE);
        controller = RideController.get(this);
        setContentView(buildContent());
        controller.setListener(this);
        updateGroupQr();
    }

    @Override protected void onDestroy() {
        if (controller != null) controller.removeListener(this);
        super.onDestroy();
    }

    private View buildContent() {
        ScrollView scroll = new ScrollView(this);
        scroll.setBackgroundColor(Color.rgb(7, 16, 25));
        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setPadding(dp(20), dp(20), dp(20), dp(36));
        scroll.addView(root, new ScrollView.LayoutParams(-1, -2));
        root.setOnApplyWindowInsetsListener((view, insets) -> {
            android.graphics.Insets bars = insets.getInsets(WindowInsets.Type.systemBars());
            view.setPadding(dp(20), dp(20) + bars.top, dp(20), dp(36) + bars.bottom);
            return insets;
        });

        TextView badge = text("完全オフライン · iPhone互換", 13, MINT);
        root.addView(badge);
        TextView title = text("圏外でも、\n仲間の声はつながる。", 34, TEXT);
        title.setTypeface(null, android.graphics.Typeface.BOLD);
        root.addView(title, margins(0, 10, 0, 8));
        root.addView(text("Android 16対応。基本4人、最大6人。親機のローカルWi-Fiだけで通話します。", 15, SECONDARY));

        LinearLayout identity = card();
        identity.addView(label("表示名"));
        nameField = input(preferences.getString("name", "ライダー"), "表示名");
        identity.addView(nameField);
        identity.addView(label("グループ名"), margins(0, 12, 0, 0));
        groupNameField = input(preferences.getString("group_name", "ツーリンググループ"), "グループ名");
        identity.addView(groupNameField);
        identity.addView(label("6桁の参加コード"), margins(0, 12, 0, 0));
        LinearLayout codeRow = new LinearLayout(this);
        codeRow.setOrientation(LinearLayout.HORIZONTAL);
        codeField = input(preferences.getString("group_code", makeCode()), "123456");
        codeField.setInputType(android.text.InputType.TYPE_CLASS_NUMBER);
        codeRow.addView(codeField, new LinearLayout.LayoutParams(0, dp(52), 1));
        Button generate = button("新規作成", CYAN);
        generate.setOnClickListener(view -> {
            codeField.setText(makeCode());
            updateGroupQr();
        });
        codeRow.addView(generate, new LinearLayout.LayoutParams(dp(112), dp(52)));
        identity.addView(codeRow);
        root.addView(identity, margins(0, 24, 0, 0));

        TextView qrLabel = label("グループ参加QR（iPhone／Android共通）");
        root.addView(qrLabel, margins(0, 22, 0, 8));
        groupQrView = new ImageView(this);
        groupQrView.setAdjustViewBounds(true);
        root.addView(groupQrView, new LinearLayout.LayoutParams(-1, dp(250)));
        Button refreshQr = button("QRを更新", CARD);
        refreshQr.setTextColor(TEXT);
        refreshQr.setOnClickListener(view -> updateGroupQr());
        root.addView(refreshQr, margins(0, 8, 0, 0));

        statusView = text("停止中", 16, MINT);
        root.addView(statusView, margins(0, 18, 0, 0));

        LinearLayout actions = card();
        Button host = button("親機として通話開始", MINT);
        host.setOnClickListener(view -> ensurePermissions(() -> {
            if (!saveAndValidate()) return;
            onStatus("ローカルWi-Fi親機を開始しています…");
            controller.startHost(name(), groupName(), groupCode());
        }));
        actions.addView(host);
        actions.addView(label("親機IP（通常は自動取得）"), margins(0, 14, 0, 0));
        hostField = input(preferences.getString("host_address", ""), "例 192.168.43.1");
        actions.addView(hostField);
        Button join = button("子機として通話開始", CYAN);
        join.setOnClickListener(view -> ensurePermissions(() -> {
            if (!saveAndValidate()) return;
            String address = hostAddress();
            if (!address.isEmpty()) hostField.setText(address);
            onStatus(address.isEmpty() ? "Android親機を探索しています…" : "親機へ接続しています: " + address);
            controller.startClient(name(), groupName(), groupCode(), address);
        }));
        actions.addView(join, margins(0, 10, 0, 0));
        Button stop = button("通話を停止", Color.rgb(168, 78, 78));
        stop.setTextColor(Color.WHITE);
        stop.setOnClickListener(view -> controller.stop());
        actions.addView(stop, margins(0, 10, 0, 0));
        root.addView(actions, margins(0, 22, 0, 0));

        participantsView = text("接続: 1 / 6", 14, SECONDARY);
        root.addView(participantsView, margins(0, 4, 0, 0));
        root.addView(text("人数は保存済みメンバーではなく、現在応答している端末数です。", 12, SECONDARY));

        hotspotView = text("親機を開始するとSSID・パスワード・親機IPを表示します。", 14, SECONDARY);
        root.addView(hotspotView, margins(0, 18, 0, 8));
        wifiQrView = new ImageView(this);
        wifiQrView.setVisibility(View.GONE);
        wifiQrView.setAdjustViewBounds(true);
        root.addView(wifiQrView, new LinearLayout.LayoutParams(-1, dp(250)));

        LinearLayout audioCard = card();
        Button output = button("音声出力を選択", CYAN);
        output.setOnClickListener(view -> showAudioOutputs());
        audioCard.addView(output);
        audioCard.addView(label("全体音量"));
        SeekBar master = new SeekBar(this);
        master.setMax(100);
        master.setProgress(Math.round(controller.masterVolume() * 100));
        master.setOnSeekBarChangeListener(new SimpleSeekListener(value -> controller.setMasterVolume(value / 100f)));
        audioCard.addView(master);
        ToggleButton mute = new ToggleButton(this);
        mute.setTextOn("マイクミュート中");
        mute.setTextOff("マイクON");
        mute.setChecked(controller.isMicrophoneMuted());
        mute.setOnCheckedChangeListener((button, checked) -> controller.setMicrophoneMuted(checked));
        audioCard.addView(mute, margins(0, 8, 0, 0));
        root.addView(audioCard, margins(0, 22, 0, 0));

        root.addView(label("参加メンバー"), margins(0, 22, 0, 8));
        peerContainer = new LinearLayout(this);
        peerContainer.setOrientation(LinearLayout.VERTICAL);
        root.addView(peerContainer);

        TextView safety = text("ペアリング・Wi-Fi接続・音声確認は必ず停車中に行ってください。走行中は操作しないでください。", 13, Color.rgb(244, 174, 74));
        root.addView(safety, margins(0, 24, 0, 0));
        return scroll;
    }

    private void showAudioOutputs() {
        if (!controller.isRunning()) {
            onError("通話を開始してから音声出力を選択してください");
            return;
        }
        if (Build.VERSION.SDK_INT < 31) {
            onError("音声出力の手動選択はAndroid 12以降に対応しています");
            return;
        }
        android.media.AudioManager manager = getSystemService(android.media.AudioManager.class);
        try {
            List<android.media.AudioDeviceInfo> devices = manager.getAvailableCommunicationDevices();
            android.media.AudioDeviceInfo current = manager.getCommunicationDevice();
            String[] names = new String[devices.size() + 1];
            names[0] = "自動（ヘッドセット優先）";
            for (int i = 0; i < devices.size(); i++) {
                android.media.AudioDeviceInfo device = devices.get(i);
                String name = device.getType() == android.media.AudioDeviceInfo.TYPE_BUILTIN_EARPIECE
                        ? "受話口" : device.getType() == android.media.AudioDeviceInfo.TYPE_BUILTIN_SPEAKER
                        ? "スピーカー" : device.getProductName().toString();
                names[i + 1] = name + (current != null && current.getId() == device.getId() ? "（使用中）" : "");
            }
            new android.app.AlertDialog.Builder(this)
                    .setTitle("通話の音声出力")
                    .setItems(names, (dialog, index) -> {
                        int id = index == 0 ? -1 : devices.get(index - 1).getId();
                        if (controller.selectAudioOutput(id)) {
                            Toast.makeText(this, "出力先の切り替えを要求しました", Toast.LENGTH_SHORT).show();
                        } else onError("切り替えできません。ヘッドセットの通話接続と権限を確認してください");
                    })
                    .setNegativeButton("閉じる", null)
                    .show();
        } catch (SecurityException error) {
            onError("Bluetoothの付近のデバイス権限を許可してください");
        }
    }

    private void updateGroupQr() {
        if (groupQrView == null) return;
        try {
            JSONObject invite = new JSONObject();
            invite.put("version", 1);
            invite.put("groupName", groupName());
            invite.put("joinCode", groupCode());
            String encoded = Base64.encodeToString(
                    invite.toString().getBytes(StandardCharsets.UTF_8),
                    Base64.URL_SAFE | Base64.NO_WRAP | Base64.NO_PADDING
            );
            groupQrView.setImageBitmap(QrRenderer.render("ridetalk://group/" + encoded, 700));
        } catch (Exception error) {
            onError("グループQRを作成できません");
        }
    }

    private boolean saveAndValidate() {
        if (groupCode().length() != 6) {
            onError("参加コードは6桁で入力してください");
            return false;
        }
        preferences.edit()
                .putString("name", name())
                .putString("group_name", groupName())
                .putString("group_code", groupCode())
                .putString("host_address", hostField == null ? "" : hostField.getText().toString().trim())
                .apply();
        updateGroupQr();
        return true;
    }

    private void ensurePermissions(Runnable action) {
        List<String> missing = new ArrayList<>();
        addMissing(missing, Manifest.permission.RECORD_AUDIO);
        if (Build.VERSION.SDK_INT >= 33) {
            addMissing(missing, Manifest.permission.NEARBY_WIFI_DEVICES);
            addMissing(missing, Manifest.permission.POST_NOTIFICATIONS);
        } else {
            addMissing(missing, Manifest.permission.ACCESS_FINE_LOCATION);
            addMissing(missing, Manifest.permission.ACCESS_COARSE_LOCATION);
        }
        if (Build.VERSION.SDK_INT >= 31) addMissing(missing, Manifest.permission.BLUETOOTH_CONNECT);
        if (missing.isEmpty()) {
            action.run();
        } else {
            pendingPermissionAction = action;
            requestPermissions(missing.toArray(new String[0]), PERMISSION_REQUEST);
        }
    }

    private void addMissing(List<String> missing, String permission) {
        if (checkSelfPermission(permission) != PackageManager.PERMISSION_GRANTED) missing.add(permission);
    }

    @Override public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] results) {
        super.onRequestPermissionsResult(requestCode, permissions, results);
        if (requestCode != PERMISSION_REQUEST) return;
        boolean microphoneAllowed = checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED;
        boolean nearbyAllowed = Build.VERSION.SDK_INT < 33
                || checkSelfPermission(Manifest.permission.NEARBY_WIFI_DEVICES) == PackageManager.PERMISSION_GRANTED;
        Runnable action = pendingPermissionAction;
        pendingPermissionAction = null;
        if (microphoneAllowed && nearbyAllowed && action != null) action.run();
        else onError("マイクと付近のデバイス権限が必要です");
    }

    @Override public void onStatus(String status) {
        runOnUiThread(() -> {
            if (statusView == null) return;
            statusView.setText(status);
            statusView.setTextColor(MINT);
        });
    }

    @Override public void onPeersChanged(List<RideController.Peer> peers) {
        runOnUiThread(() -> {
            if (peerContainer == null) return;
            participantsView.setText("接続: " + (peers.size() + 1) + " / 6");
            peerContainer.removeAllViews();
            if (peers.isEmpty()) {
                peerContainer.addView(text("ほかの端末を待っています", 14, SECONDARY));
                return;
            }
            for (RideController.Peer peer : peers) peerContainer.addView(peerRow(peer), margins(0, 0, 0, 10));
        });
    }

    @Override public void onHotspotStarted(HotspotController.HotspotInfo info) {
        runOnUiThread(() -> {
            hotspotView.setText("SSID: " + info.ssid + "\nパスワード: " + info.passphrase + "\n親機IP: " + info.hostAddress);
            try {
                wifiQrView.setImageBitmap(QrRenderer.render(info.wifiQrPayload(), 700));
                wifiQrView.setVisibility(View.VISIBLE);
            } catch (Exception error) {
                onError("Wi-Fi QRを作成できません");
            }
        });
    }

    @Override public void onError(String message) {
        runOnUiThread(() -> {
            if (statusView != null) {
                statusView.setText(message);
                statusView.setTextColor(Color.rgb(255, 140, 120));
            }
            Toast.makeText(this, message, Toast.LENGTH_LONG).show();
        });
    }

    private View peerRow(RideController.Peer peer) {
        LinearLayout card = card();
        TextView name = text(peer.name + (peer.remoteMuted ? "（相手マイクOFF）" : ""), 16, TEXT);
        card.addView(name);
        card.addView(text(peer.latencyMilliseconds + " ms", 12, SECONDARY));
        SeekBar volume = new SeekBar(this);
        volume.setMax(100);
        volume.setProgress(Math.round(peer.volume * 100));
        volume.setOnSeekBarChangeListener(new SimpleSeekListener(value -> controller.setPeerVolume(peer.id, value / 100f)));
        card.addView(volume);
        ToggleButton mute = new ToggleButton(this);
        mute.setTextOn("個別ミュート中");
        mute.setTextOff("この人の音声ON");
        mute.setChecked(peer.locallyMuted);
        mute.setOnCheckedChangeListener((button, checked) -> controller.setPeerMuted(peer.id, checked));
        card.addView(mute);
        return card;
    }

    private LinearLayout card() {
        LinearLayout card = new LinearLayout(this);
        card.setOrientation(LinearLayout.VERTICAL);
        card.setPadding(dp(16), dp(16), dp(16), dp(16));
        card.setBackgroundColor(CARD);
        return card;
    }

    private TextView label(String value) {
        TextView label = text(value, 13, SECONDARY);
        label.setTypeface(null, android.graphics.Typeface.BOLD);
        return label;
    }

    private EditText input(String value, String hint) {
        EditText input = new EditText(this);
        input.setText(value);
        input.setHint(hint);
        input.setTextColor(TEXT);
        input.setHintTextColor(SECONDARY);
        input.setSingleLine(true);
        input.setBackgroundColor(Color.rgb(9, 25, 34));
        input.setPadding(dp(12), 0, dp(12), 0);
        return input;
    }

    private Button button(String title, int color) {
        Button button = new Button(this);
        button.setText(title);
        button.setTextColor(Color.BLACK);
        button.setBackgroundColor(color);
        button.setAllCaps(false);
        return button;
    }

    private TextView text(String value, int sp, int color) {
        TextView text = new TextView(this);
        text.setText(value);
        text.setTextSize(sp);
        text.setTextColor(color);
        text.setLineSpacing(0, 1.08f);
        return text;
    }

    private LinearLayout.LayoutParams margins(int left, int top, int right, int bottom) {
        LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(-1, -2);
        params.setMargins(dp(left), dp(top), dp(right), dp(bottom));
        return params;
    }

    private int dp(int value) {
        return Math.round(value * getResources().getDisplayMetrics().density);
    }

    private String name() {
        return nameField == null || nameField.getText().toString().trim().isEmpty()
                ? "ライダー" : nameField.getText().toString().trim();
    }

    private String groupName() {
        return groupNameField == null || groupNameField.getText().toString().trim().isEmpty()
                ? "ツーリンググループ" : groupNameField.getText().toString().trim();
    }

    private String groupCode() {
        return codeField == null ? preferences.getString("group_code", "000000")
                : codeField.getText().toString().replaceAll("[^0-9]", "");
    }

    private String hostAddress() {
        String entered = hostField == null ? "" : hostField.getText().toString().trim();
        return entered.isEmpty() ? UdpRideTransport.currentGateway(this) : entered;
    }

    private String makeCode() {
        return String.format(java.util.Locale.US, "%06d", random.nextInt(1_000_000));
    }

    private static final class SimpleSeekListener implements SeekBar.OnSeekBarChangeListener {
        interface Callback { void changed(int value); }
        private final Callback callback;
        SimpleSeekListener(Callback callback) { this.callback = callback; }
        @Override public void onProgressChanged(SeekBar seekBar, int progress, boolean fromUser) {
            if (fromUser) callback.changed(progress);
        }
        @Override public void onStartTrackingTouch(SeekBar seekBar) {}
        @Override public void onStopTrackingTouch(SeekBar seekBar) {}
    }
}
