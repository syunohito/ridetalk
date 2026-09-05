package com.ridetalk.android;

import android.content.Context;
import android.media.AudioAttributes;
import android.media.AudioDeviceInfo;
import android.media.AudioDeviceCallback;
import android.media.audiofx.AcousticEchoCanceler;
import android.os.Handler;
import android.os.Looper;
import android.media.AudioFormat;
import android.media.AudioManager;
import android.media.AudioRecord;
import android.media.AudioTrack;
import android.media.MediaRecorder;
import android.os.Build;

import java.io.Closeable;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;

final class RideAudioEngine implements Closeable {
    interface CaptureListener {
        void onFrame(byte[] opus, float level);
        void onError(String message, Throwable error);
    }

    private static final int SAMPLE_RATE = 16000;
    private static final int FRAME_SAMPLES = 320;

    private final AudioManager audioManager;
    private final Context context;
    private final Map<String, PlaybackState> playback = new ConcurrentHashMap<>();
    private volatile boolean running;
    private volatile boolean microphoneMuted;
    private volatile float masterVolume = 1f;
    private AudioRecord recorder;
    private OpusCodec.Encoder encoder;
    private Thread captureThread;
    private AcousticEchoCanceler echoCanceler;
    private int selectedOutputID = -1;
    private boolean routeCallbackRegistered;
    private final AudioDeviceCallback routeCallback = new AudioDeviceCallback() {
        @Override public void onAudioDevicesAdded(AudioDeviceInfo[] devices) { refreshRoute(); }
        @Override public void onAudioDevicesRemoved(AudioDeviceInfo[] devices) { refreshRoute(); }
    };

    RideAudioEngine(Context context) {
        this.context = context.getApplicationContext();
        audioManager = (AudioManager) context.getApplicationContext().getSystemService(Context.AUDIO_SERVICE);
    }

    synchronized void start(CaptureListener listener) {
        if (running) return;
        if (context.checkSelfPermission(android.Manifest.permission.RECORD_AUDIO)
                != android.content.pm.PackageManager.PERMISSION_GRANTED) {
            throw new SecurityException("マイク権限がありません");
        }
        try {
            int minimum = AudioRecord.getMinBufferSize(
                    SAMPLE_RATE,
                    AudioFormat.CHANNEL_IN_MONO,
                    AudioFormat.ENCODING_PCM_16BIT
            );
            int bufferBytes = Math.max(minimum, FRAME_SAMPLES * 2 * 6);
            recorder = new AudioRecord.Builder()
                    .setAudioSource(MediaRecorder.AudioSource.VOICE_COMMUNICATION)
                    .setAudioFormat(new AudioFormat.Builder()
                            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                            .setSampleRate(SAMPLE_RATE)
                            .setChannelMask(AudioFormat.CHANNEL_IN_MONO)
                            .build())
                    .setBufferSizeInBytes(bufferBytes)
                    .build();
            if (recorder.getState() != AudioRecord.STATE_INITIALIZED) {
                throw new IllegalStateException("マイクを初期化できません");
            }

            encoder = new OpusCodec.Encoder();
            try {
                if (AcousticEchoCanceler.isAvailable()) {
                    echoCanceler = AcousticEchoCanceler.create(recorder.getAudioSessionId());
                    if (echoCanceler != null) echoCanceler.setEnabled(true);
                }
            } catch (RuntimeException error) {
                android.util.Log.w("RideTalk", "Echo cancellation unavailable", error);
            }
            audioManager.setMode(AudioManager.MODE_IN_COMMUNICATION);
            selectCommunicationDevice();
            recorder.startRecording();
            if (recorder.getRecordingState() != AudioRecord.RECORDSTATE_RECORDING) {
                throw new IllegalStateException("マイク録音を開始できません");
            }
            running = true;
            audioManager.registerAudioDeviceCallback(routeCallback, new Handler(Looper.getMainLooper()));
            routeCallbackRegistered = true;
            captureThread = new Thread(() -> captureLoop(listener), "RideTalk-AudioCapture");
            captureThread.setPriority(Thread.MAX_PRIORITY);
            captureThread.start();
        } catch (RuntimeException | Error error) {
            releaseResources();
            throw error;
        }
    }

    private void captureLoop(CaptureListener listener) {
        short[] frame = new short[FRAME_SAMPLES];
        VoiceNoiseGate gate = new VoiceNoiseGate();
        while (running) {
            int offset = 0;
            while (running && offset < FRAME_SAMPLES) {
                int count = recorder.read(frame, offset, FRAME_SAMPLES - offset, AudioRecord.READ_BLOCKING);
                if (count < 0) {
                    if (!running) return;
                    running = false;
                    listener.onError("マイク入力エラー: " + count, null);
                    return;
                }
                if (count == 0) continue;
                offset += count;
            }
            if (!running || microphoneMuted) continue;

            float level = gate.process(frame);
            byte[] encoded = encoder.encode(frame);
            if (encoded == null) {
                running = false;
                listener.onError("Opus音声を圧縮できません", null);
                return;
            }
            // Opus DTX packets are one or two bytes. They carry no useful speech and
            // should not wake the radio or the UI fifty times per second.
            if (encoded != null && encoded.length > 2) listener.onFrame(encoded, level);
        }
    }

    synchronized void play(String peerID, long voiceSequence, byte[] opus) {
        if (!running || opus == null) return;
        PlaybackState state = playback.computeIfAbsent(peerID, ignored -> new PlaybackState());
        state.setVolume(masterVolume * state.peerVolume);
        state.decodeAndPlay(voiceSequence, opus);
    }

    synchronized void setMasterVolume(float volume) {
        masterVolume = clamp(volume);
        for (PlaybackState state : playback.values()) {
            state.setVolume(masterVolume * state.peerVolume);
        }
    }

    synchronized void setPeerVolume(String peerID, float volume) {
        if (!running) return;
        PlaybackState state = playback.computeIfAbsent(peerID, ignored -> new PlaybackState());
        state.peerVolume = clamp(volume);
        state.setVolume(masterVolume * state.peerVolume);
    }

    synchronized void removePeer(String peerID) {
        PlaybackState state = playback.remove(peerID);
        if (state != null) state.close();
    }

    void setMicrophoneMuted(boolean muted) {
        microphoneMuted = muted;
    }

    private void selectCommunicationDevice() {
        if (Build.VERSION.SDK_INT < 31) return;
        try {
            java.util.List<AudioDeviceInfo> devices = audioManager.getAvailableCommunicationDevices();
            if (selectedOutputID != -1) {
                for (AudioDeviceInfo device : devices) {
                    if (device.getId() == selectedOutputID && audioManager.setCommunicationDevice(device)) return;
                }
                selectedOutputID = -1;
            }
            AudioDeviceInfo fallback = null;
            AudioDeviceInfo receiver = null;
            AudioDeviceInfo speaker = null;
            for (AudioDeviceInfo device : devices) {
                if (device.getType() == AudioDeviceInfo.TYPE_BLUETOOTH_SCO
                        || device.getType() == AudioDeviceInfo.TYPE_BLE_HEADSET) {
                    if (audioManager.setCommunicationDevice(device)) return;
                }
                if (device.getType() == AudioDeviceInfo.TYPE_WIRED_HEADSET
                        || device.getType() == AudioDeviceInfo.TYPE_WIRED_HEADPHONES
                        || device.getType() == AudioDeviceInfo.TYPE_USB_HEADSET) {
                    fallback = device;
                } else if (device.getType() == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER) {
                    speaker = device;
                } else if (device.getType() == AudioDeviceInfo.TYPE_BUILTIN_EARPIECE) {
                    receiver = device;
                }
            }
            if (fallback != null && audioManager.setCommunicationDevice(fallback)) return;
            if (receiver != null && audioManager.setCommunicationDevice(receiver)) return;
            if (speaker != null) audioManager.setCommunicationDevice(speaker);
        } catch (SecurityException ignored) {}
    }

    private synchronized void refreshRoute() {
        if (running) selectCommunicationDevice();
    }

    synchronized boolean selectOutput(int deviceID) {
        if (!running || Build.VERSION.SDK_INT < 31) return false;
        if (deviceID == -1) {
            selectedOutputID = -1;
            selectCommunicationDevice();
            return true;
        }
        try {
            for (AudioDeviceInfo device : audioManager.getAvailableCommunicationDevices()) {
                if (device.getId() == deviceID && audioManager.setCommunicationDevice(device)) {
                    selectedOutputID = deviceID;
                    return true;
                }
            }
        } catch (SecurityException ignored) {}
        return false;
    }

    @Override public synchronized void close() {
        running = false;
        releaseResources();
    }

    private void releaseResources() {
        running = false;
        if (routeCallbackRegistered) audioManager.unregisterAudioDeviceCallback(routeCallback);
        routeCallbackRegistered = false;
        if (recorder != null) {
            try { recorder.stop(); } catch (Exception ignored) {}
        }
        if (captureThread != null && captureThread != Thread.currentThread()) {
            try { captureThread.join(500); } catch (InterruptedException ignored) {
                Thread.currentThread().interrupt();
            }
        }
        captureThread = null;
        if (echoCanceler != null) echoCanceler.release();
        echoCanceler = null;
        if (recorder != null) recorder.release();
        recorder = null;
        if (encoder != null) encoder.close();
        encoder = null;
        for (PlaybackState state : playback.values()) state.close();
        playback.clear();
        try {
            if (Build.VERSION.SDK_INT >= 31) audioManager.clearCommunicationDevice();
            audioManager.setMode(AudioManager.MODE_NORMAL);
        } catch (RuntimeException ignored) {}
    }

    private static float clamp(float value) {
        return Math.max(0f, Math.min(1f, value));
    }

    private static final class PlaybackState implements Closeable {
        final OpusCodec.Decoder decoder = new OpusCodec.Decoder();
        AudioTrack track;
        volatile float peerVolume = 1f;
        Long lastSequence;

        PlaybackState() {
            try {
            int minimum = AudioTrack.getMinBufferSize(
                    SAMPLE_RATE,
                    AudioFormat.CHANNEL_OUT_MONO,
                    AudioFormat.ENCODING_PCM_16BIT
            );
            track = new AudioTrack.Builder()
                    .setAudioAttributes(new AudioAttributes.Builder()
                            .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                            .build())
                    .setAudioFormat(new AudioFormat.Builder()
                            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                            .setSampleRate(SAMPLE_RATE)
                            .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                            .build())
                    .setBufferSizeInBytes(Math.max(minimum, FRAME_SAMPLES * 2 * 6))
                    .setTransferMode(AudioTrack.MODE_STREAM)
                    .setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY)
                    .build();
            track.play();
            } catch (RuntimeException | Error error) {
                if (track != null) track.release();
                decoder.close();
                throw error;
            }
        }

        synchronized void decodeAndPlay(long sequence, byte[] packet) {
            if (lastSequence != null) {
                long distance = (sequence - lastSequence) & 0xffffffffL;
                if (distance == 0 || distance >= 0x80000000L) return;
                if (distance > 1) {
                    int plcFrames = (int) Math.min(Math.max(0, distance - 2), 2);
                    for (int index = 0; index < plcFrames; index++) write(decoder.decode(null, false));
                    write(decoder.decode(packet, true));
                }
            }
            write(decoder.decode(packet, false));
            lastSequence = sequence;
        }

        void setVolume(float volume) {
            track.setVolume(clamp(volume));
        }

        private void write(short[] pcm) {
            if (pcm != null) track.write(pcm, 0, pcm.length, AudioTrack.WRITE_NON_BLOCKING);
        }

        @Override public void close() {
            try { track.stop(); } catch (Exception ignored) {}
            track.release();
            decoder.close();
        }
    }
}
