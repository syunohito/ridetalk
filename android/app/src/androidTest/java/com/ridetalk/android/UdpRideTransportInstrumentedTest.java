package com.ridetalk.android;

import static org.junit.Assert.assertArrayEquals;
import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertNotNull;
import static org.junit.Assert.assertNull;
import static org.junit.Assert.assertTrue;
import static org.junit.Assert.assertFalse;

import android.content.Context;
import androidx.test.ext.junit.runners.AndroidJUnit4;
import androidx.test.platform.app.InstrumentationRegistry;

import org.junit.Test;
import org.junit.runner.RunWith;

import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicReference;

@RunWith(AndroidJUnit4.class)
public final class UdpRideTransportInstrumentedTest {
    @Test public void clientCanStartBeforeHostWithoutErrorSpam() throws Exception {
        Context context = InstrumentationRegistry.getInstrumentation().getTargetContext();
        AtomicReference<Throwable> failure = new AtomicReference<>();
        CountDownLatch connected = new CountDownLatch(1);
        UdpRideTransport client = new UdpRideTransport(context, false, "456789", "Late host",
                "11111111-1111-1111-1111-111111111111", "Client", "127.0.0.1",
                listener("22222222-2222-2222-2222-222222222222", new byte[0],
                        connected, new CountDownLatch(1), failure));
        UdpRideTransport host = new UdpRideTransport(context, true, "456789", "Late host",
                "22222222-2222-2222-2222-222222222222", "Host", "", quietListener(failure));
        try {
            client.start();
            // Force initial hellos to reach an unopened UDP port.
            Thread.sleep(2300);
            host.start();
            assertTrue("遅れて起動した親機へ接続できません", connected.await(8, TimeUnit.SECONDS));
            if (failure.get() != null) throw new AssertionError("親機起動待ちでエラーが発生しました", failure.get());
        } finally {
            client.close();
            host.close();
        }
    }

    @Test public void audioPreferencesSurviveStopAndControllerReattachment() {
        Context context = InstrumentationRegistry.getInstrumentation().getTargetContext();
        InstrumentationRegistry.getInstrumentation().runOnMainSync(() -> {
            RideController controller = RideController.get(context);
            try {
                controller.setMicrophoneMuted(true);
                controller.setMasterVolume(0.25f);
                controller.stop();
                RideController reattached = RideController.get(context);
                assertTrue("停止後にマイクミュートが解除されました", reattached.isMicrophoneMuted());
                assertEquals(0.25f, reattached.masterVolume(), 0.001f);
            } finally {
                controller.setMicrophoneMuted(false);
                controller.setMasterVolume(1f);
            }
        });
    }

    @Test public void audioEngineCanStartPlayAndStopRepeatedly() throws Exception {
        Context context = InstrumentationRegistry.getInstrumentation().getTargetContext();
        InstrumentationRegistry.getInstrumentation().getUiAutomation().grantRuntimePermission(
                context.getPackageName(), android.Manifest.permission.RECORD_AUDIO);
        assertEquals(android.content.pm.PackageManager.PERMISSION_GRANTED,
                context.checkSelfPermission(android.Manifest.permission.MODIFY_AUDIO_SETTINGS));
        AtomicReference<Throwable> failure = new AtomicReference<>();
        short[] pcm = new short[320];
        for (int i = 0; i < pcm.length; i++) pcm[i] = (short) (12000 * Math.sin(i * 0.17));
        try (OpusCodec.Encoder encoder = new OpusCodec.Encoder()) {
            byte[] opus = encoder.encode(pcm);
            assertNotNull(opus);
            for (int attempt = 0; attempt < 3; attempt++) {
                try (RideAudioEngine engine = new RideAudioEngine(context)) {
                    InstrumentationRegistry.getInstrumentation().runOnMainSync(() -> engine.start(
                            new RideAudioEngine.CaptureListener() {
                                @Override public void onFrame(byte[] bytes, float level) {}
                                @Override public void onError(String message, Throwable error) {
                                    failure.compareAndSet(null, new AssertionError(message, error));
                                }
                            }));
                    for (int peer = 0; peer < 5; peer++) {
                        String id = "audio-test-" + peer;
                        engine.play(id, 1, opus);
                        engine.setPeerVolume(id, 0.5f);
                        engine.play(id, 3, opus);
                        engine.removePeer(id);
                    }
                    engine.setMicrophoneMuted(true);
                    android.media.AudioManager manager = context.getSystemService(android.media.AudioManager.class);
                    for (android.media.AudioDeviceInfo device : manager.getAvailableCommunicationDevices()) {
                        if (device.getType() == android.media.AudioDeviceInfo.TYPE_BUILTIN_SPEAKER
                                || device.getType() == android.media.AudioDeviceInfo.TYPE_BUILTIN_EARPIECE) {
                            assertTrue("内蔵出力への切り替えが拒否されました", engine.selectOutput(device.getId()));
                        }
                    }
                    assertFalse("存在しない出力先が選択されました", engine.selectOutput(Integer.MAX_VALUE));
                    assertTrue(engine.selectOutput(-1));
                }
            }
        }
        assertNull("音声開始・再生・停止でエラーが発生しました", failure.get());
    }

    @Test public void clientRejectsItsOwnVoiceEvenWithUppercaseSenderID() throws Exception {
        Context context = InstrumentationRegistry.getInstrumentation().getTargetContext();
        String localID = "abcdefab-abcd-abcd-abcd-abcdefabcdef";
        java.util.concurrent.atomic.AtomicInteger received = new java.util.concurrent.atomic.AtomicInteger();
        CountDownLatch remoteReceived = new CountDownLatch(1);
        AtomicReference<Throwable> failure = new AtomicReference<>();
        try (java.net.DatagramSocket fakeHost = new java.net.DatagramSocket(LanPacket.PORT)) {
            fakeHost.setSoTimeout(5000);
            UdpRideTransport client = new UdpRideTransport(context, false, "123456", "Echo", localID,
                    "Self", "127.0.0.1", new UdpRideTransport.Listener() {
                        @Override public void onPacket(LanPacket packet) {
                            received.incrementAndGet();
                            if (!localID.equalsIgnoreCase(packet.senderID)) remoteReceived.countDown();
                        }
                        @Override public void onPeerLost(String id) {}
                        @Override public void onStatus(String status) {}
                        @Override public void onError(String message, Throwable error) {
                            recordUnexpectedError(message, error, failure);
                        }
                    });
            try {
                client.start();
                java.net.DatagramPacket hello = new java.net.DatagramPacket(new byte[1400], 1400);
                fakeHost.receive(hello);
                byte[] reflected = LanPacket.voice("123456", "Echo", localID.toUpperCase(java.util.Locale.ROOT),
                        "Self", 1, 1, 0.5f, new byte[] {1,2,3}).encode();
                fakeHost.send(new java.net.DatagramPacket(reflected, reflected.length, hello.getSocketAddress()));
                byte[] remote = LanPacket.hello("123456", "Echo",
                        "11111111-1111-1111-1111-111111111111", "Remote").encode();
                fakeHost.send(new java.net.DatagramPacket(remote, remote.length, hello.getSocketAddress()));
                assertTrue("他端末の受信も停止しています", remoteReceived.await(3, TimeUnit.SECONDS));
                assertEquals("自分の音声が再生側へ渡りました", 1, received.get());
                assertNull(failure.get());
            } finally { client.close(); }
        }
    }

    @Test public void nativeOpusRoundTripKeepsTwentyMillisecondFrame() {
        short[] pcm = new short[320];
        for (int index = 0; index < pcm.length; index++) {
            double phase = 2.0 * Math.PI * 440.0 * index / 16_000.0;
            pcm[index] = (short) (Math.sin(phase) * 12_000.0);
        }

        try (OpusCodec.Encoder encoder = new OpusCodec.Encoder();
             OpusCodec.Decoder decoder = new OpusCodec.Decoder()) {
            byte[] packet = encoder.encode(pcm);
            assertNotNull("Opusエンコード結果がnullです", packet);
            assertTrue("Opus音声パケットが空です", packet.length > 2);

            short[] decoded = decoder.decode(packet, false);
            assertNotNull("Opusデコード結果がnullです", decoded);
            assertEquals("20ms音声のサンプル数が一致しません", pcm.length, decoded.length);
        }
    }

    @Test public void hostAndClientExchangeVoiceWhenStartedAndSentFromMainThread() throws Exception {
        Context context = InstrumentationRegistry.getInstrumentation().getTargetContext();
        byte[] hostAudio = new byte[] {10, 11, 12};
        byte[] clientAudio = new byte[] {20, 21, 22};
        CountDownLatch hostSawClient = new CountDownLatch(1);
        CountDownLatch clientSawHost = new CountDownLatch(1);
        CountDownLatch hostReceivedVoice = new CountDownLatch(1);
        CountDownLatch clientReceivedVoice = new CountDownLatch(1);
        AtomicReference<Throwable> failure = new AtomicReference<>();

        UdpRideTransport host = new UdpRideTransport(
                context,
                true,
                "123456",
                "混在テスト",
                "11111111-1111-1111-1111-111111111111",
                "Android親機",
                "",
                listener(
                        "22222222-2222-2222-2222-222222222222",
                        clientAudio,
                        hostSawClient,
                        hostReceivedVoice,
                        failure
                )
        );
        UdpRideTransport client = new UdpRideTransport(
                context,
                false,
                "123456",
                "混在テスト",
                "22222222-2222-2222-2222-222222222222",
                "Android子機",
                "127.0.0.1",
                listener(
                        "11111111-1111-1111-1111-111111111111",
                        hostAudio,
                        clientSawHost,
                        clientReceivedVoice,
                        failure
                )
        );

        try {
            InstrumentationRegistry.getInstrumentation().runOnMainSync(() -> {
                host.start();
                client.start();
            });

            assertTrue("親機が子機のHelloを受信できません", hostSawClient.await(8, TimeUnit.SECONDS));
            assertTrue("子機が親機のHelloを受信できません", clientSawHost.await(8, TimeUnit.SECONDS));
            assertNull("開始処理で例外が発生しました", failure.get());

            InstrumentationRegistry.getInstrumentation().runOnMainSync(() -> {
                host.send(LanPacket.voice(
                        "123456", "混在テスト",
                        "11111111-1111-1111-1111-111111111111", "Android親機",
                        1, 1, 0.5f, hostAudio
                ));
                client.send(LanPacket.voice(
                        "123456", "混在テスト",
                        "22222222-2222-2222-2222-222222222222", "Android子機",
                        1, 1, 0.5f, clientAudio
                ));
            });

            assertTrue("親機が子機の音声パケットを受信できません", hostReceivedVoice.await(5, TimeUnit.SECONDS));
            assertTrue("子機が親機の音声パケットを受信できません", clientReceivedVoice.await(5, TimeUnit.SECONDS));
            assertNull("UDP送受信で例外が発生しました", failure.get());
        } finally {
            client.close();
            host.close();
        }
    }

    @Test public void hostRelaysBetweenTwoClientsAndExpiresAbruptDeparture() throws Exception {
        Context context = InstrumentationRegistry.getInstrumentation().getTargetContext();
        String hostID = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa";
        String clientAID = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb";
        String clientBID = "cccccccc-cccc-cccc-cccc-cccccccccccc";
        byte[] clientAAudio = new byte[] {31, 32, 33, 34};
        Set<String> clientsSeenByHost = ConcurrentHashMap.newKeySet();
        CountDownLatch hostSawBothClients = new CountDownLatch(2);
        CountDownLatch clientBReceivedRelayedVoice = new CountDownLatch(1);
        CountDownLatch clientBReceivedLeaving = new CountDownLatch(1);
        CountDownLatch hostExpiredClientB = new CountDownLatch(1);
        AtomicReference<Throwable> failure = new AtomicReference<>();

        UdpRideTransport host = new UdpRideTransport(
                context, true, "234567", "三台中継テスト", hostID, "親機", "",
                new UdpRideTransport.Listener() {
                    @Override public void onPacket(LanPacket packet) {
                        if ("hello".equals(packet.kind)
                                && (clientAID.equals(packet.senderID) || clientBID.equals(packet.senderID))
                                && clientsSeenByHost.add(packet.senderID)) {
                            hostSawBothClients.countDown();
                        }
                    }

                    @Override public void onPeerLost(String peerID) {
                        if (clientBID.equals(peerID)) hostExpiredClientB.countDown();
                    }

                    @Override public void onStatus(String status) {}

                    @Override public void onError(String message, Throwable error) {
                        recordUnexpectedError(message, error, failure);
                    }
                },
                3000,
                250
        );
        UdpRideTransport clientA = new UdpRideTransport(
                context, false, "234567", "三台中継テスト", clientAID, "子機A", "127.0.0.1",
                quietListener(failure)
        );
        UdpRideTransport clientB = new UdpRideTransport(
                context, false, "234567", "三台中継テスト", clientBID, "子機B", "127.0.0.1",
                new UdpRideTransport.Listener() {
                    @Override public void onPacket(LanPacket packet) {
                        if (!clientAID.equals(packet.senderID)) return;
                        try {
                            if ("voice".equals(packet.kind)) {
                                assertArrayEquals(clientAAudio, packet.audio);
                                clientBReceivedRelayedVoice.countDown();
                            } else if ("leaving".equals(packet.kind)) {
                                clientBReceivedLeaving.countDown();
                            }
                        } catch (Throwable error) {
                            failure.compareAndSet(null, error);
                        }
                    }

                    @Override public void onPeerLost(String peerID) {}

                    @Override public void onStatus(String status) {}

                    @Override public void onError(String message, Throwable error) {
                        recordUnexpectedError(message, error, failure);
                    }
                }
        );

        try {
            InstrumentationRegistry.getInstrumentation().runOnMainSync(() -> {
                host.start();
                clientA.start();
                clientB.start();
            });
            assertTrue("親機が2台の子機を認識できません", hostSawBothClients.await(8, TimeUnit.SECONDS));
            assertNull("3台開始時に例外が発生しました", failure.get());

            InstrumentationRegistry.getInstrumentation().runOnMainSync(() -> clientA.send(LanPacket.voice(
                    "234567", "三台中継テスト", clientAID, "子機A", 1, 1, 0.5f, clientAAudio
            )));
            assertTrue("子機Aの音声が子機Bへ中継されません",
                    clientBReceivedRelayedVoice.await(5, TimeUnit.SECONDS));

            InstrumentationRegistry.getInstrumentation().runOnMainSync(() -> clientA.closeGracefully(
                    LanPacket.leaving("234567", "三台中継テスト", clientAID, "子機A", 2)
            ));
            assertTrue("graceful shutdownの退出通知が他の子機へ届きません",
                    clientBReceivedLeaving.await(5, TimeUnit.SECONDS));

            clientB.close();
            assertTrue("突然切断した子機がtimeout後も親機から削除されません",
                    hostExpiredClientB.await(5, TimeUnit.SECONDS));
            assertNull("中継・退出・timeout処理で例外が発生しました", failure.get());
        } finally {
            clientB.close();
            clientA.close();
            host.close();
        }
    }

    @Test public void reconnectingSenderDoesNotConsumeTwoOfFiveClientSlots() throws Exception {
        Context context = InstrumentationRegistry.getInstrumentation().getTargetContext();
        String[] clientIDs = {
                "dddddddd-dddd-dddd-dddd-dddddddddddd",
                "dddddddd-dddd-dddd-dddd-dddddddddddd",
                "eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee",
                "ffffffff-ffff-ffff-ffff-ffffffffffff",
                "99999999-9999-9999-9999-999999999999",
                "88888888-8888-8888-8888-888888888888"
        };
        Set<String> uniqueClients = ConcurrentHashMap.newKeySet();
        CountDownLatch hostSawFiveUniqueClients = new CountDownLatch(5);
        AtomicReference<Throwable> failure = new AtomicReference<>();
        UdpRideTransport host = new UdpRideTransport(
                context, true, "345678", "再接続テスト",
                "77777777-7777-7777-7777-777777777777", "親機", "",
                new UdpRideTransport.Listener() {
                    @Override public void onPacket(LanPacket packet) {
                        if ("hello".equals(packet.kind) && uniqueClients.add(packet.senderID)) {
                            hostSawFiveUniqueClients.countDown();
                        }
                    }
                    @Override public void onPeerLost(String peerID) {}
                    @Override public void onStatus(String status) {}
                    @Override public void onError(String message, Throwable error) {
                        recordUnexpectedError(message, error, failure);
                    }
                }
        );
        UdpRideTransport[] clients = new UdpRideTransport[clientIDs.length];
        for (int index = 0; index < clientIDs.length; index++) {
            clients[index] = new UdpRideTransport(
                    context, false, "345678", "再接続テスト",
                    clientIDs[index], "子機" + index, "127.0.0.1", quietListener(failure)
            );
        }

        try {
            InstrumentationRegistry.getInstrumentation().runOnMainSync(() -> {
                host.start();
                for (UdpRideTransport client : clients) client.start();
            });
            assertTrue("同一senderIDの再接続が枠を二重消費しました",
                    hostSawFiveUniqueClients.await(8, TimeUnit.SECONDS));
            assertEquals("親機が保持する一意な子機数が不正です", 5, uniqueClients.size());
            if (failure.get() != null) throw new AssertionError("5台接続・再接続処理で例外が発生しました", failure.get());
        } finally {
            for (UdpRideTransport client : clients) client.close();
            host.close();
        }
    }

    private static UdpRideTransport.Listener listener(
            String expectedSender,
            byte[] expectedAudio,
            CountDownLatch hello,
            CountDownLatch voice,
            AtomicReference<Throwable> failure
    ) {
        return new UdpRideTransport.Listener() {
            @Override public void onPacket(LanPacket packet) {
                if (!expectedSender.equals(packet.senderID)) return;
                if ("hello".equals(packet.kind)) hello.countDown();
                if ("voice".equals(packet.kind)) {
                    try {
                        assertArrayEquals(expectedAudio, packet.audio);
                        voice.countDown();
                    } catch (Throwable error) {
                        failure.compareAndSet(null, error);
                    }
                }
            }

            @Override public void onPeerLost(String peerID) {}

            @Override public void onStatus(String status) {}

            @Override public void onError(String message, Throwable error) {
                recordUnexpectedError(message, error, failure);
            }
        };
    }

    private static UdpRideTransport.Listener quietListener(AtomicReference<Throwable> failure) {
        return new UdpRideTransport.Listener() {
            @Override public void onPacket(LanPacket packet) {}
            @Override public void onPeerLost(String peerID) {}
            @Override public void onStatus(String status) {}
            @Override public void onError(String message, Throwable error) {
                recordUnexpectedError(message, error, failure);
            }
        };
    }

    private static void recordUnexpectedError(
            String message,
            Throwable error,
            AtomicReference<Throwable> failure
    ) {
        // NSD publication is irrelevant to loopback tests and can briefly collide
        // with a service being unregistered by a preceding test.
        if (message != null && message.startsWith("親機の自動検出を開始できません")) return;
        AssertionError assertion = new AssertionError(message == null ? "transport error" : message);
        if (error != null) assertion.initCause(error);
        failure.compareAndSet(null, assertion);
    }
}
