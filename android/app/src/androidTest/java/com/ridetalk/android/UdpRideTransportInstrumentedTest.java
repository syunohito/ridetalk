package com.ridetalk.android;

import static org.junit.Assert.assertArrayEquals;
import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertNotNull;
import static org.junit.Assert.assertNull;
import static org.junit.Assert.assertTrue;

import android.content.Context;
import android.os.NetworkOnMainThreadException;

import androidx.test.ext.junit.runners.AndroidJUnit4;
import androidx.test.platform.app.InstrumentationRegistry;

import org.junit.Test;
import org.junit.runner.RunWith;

import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicReference;

@RunWith(AndroidJUnit4.class)
public final class UdpRideTransportInstrumentedTest {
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

            @Override public void onStatus(String status) {}

            @Override public void onError(String message, Throwable error) {
                Throwable cause = error == null ? new AssertionError(message) : error;
                if (cause instanceof NetworkOnMainThreadException) failure.compareAndSet(null, cause);
            }
        };
    }
}
