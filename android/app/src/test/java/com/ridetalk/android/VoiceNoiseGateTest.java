package com.ridetalk.android;

import org.junit.Test;
import static org.junit.Assert.*;
import java.util.Arrays;

public final class VoiceNoiseGateTest {
    private short[] frame(int amplitude) {
        short[] result = new short[320];
        Arrays.fill(result, (short) amplitude);
        return result;
    }

    @Test public void quietVoiceAndWordEndingsSurvive() {
        VoiceNoiseGate gate = new VoiceNoiseGate();
        assertTrue(gate.process(frame(200)) > 0);
        for (int i = 0; i < VoiceNoiseGate.HANGOVER_FRAMES; i++) {
            short[] quietEnding = frame(30);
            assertTrue(gate.process(quietEnding) > 0);
            assertEquals(30, quietEnding[0]);
        }
        assertEquals(0f, gate.process(frame(30)), 0f);
        assertTrue(gate.process(frame(200)) > 0);
    }

    @Test public void silenceAndLowBackgroundStayClosed() {
        VoiceNoiseGate gate = new VoiceNoiseGate();
        short[] noise = frame(30);
        assertEquals(0f, gate.process(noise), 0f);
        assertEquals(0, noise[0]);
        assertEquals(0f, gate.process(frame(0)), 0f);
    }
}
