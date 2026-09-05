package com.ridetalk.android;

/** Matches the iOS gate; holding it open does not delay audio. */
final class VoiceNoiseGate {
    static final float OPEN_THRESHOLD = 0.003f;
    static final float CLOSE_THRESHOLD = 0.0015f;
    static final int HANGOVER_FRAMES = 25;
    private boolean open;
    private int remainingFrames;

    float process(short[] samples) {
        if (samples.length == 0) return 0;
        double sum = 0;
        for (short sample : samples) {
            double normalized = sample / 32767.0;
            sum += normalized * normalized;
        }
        float rms = (float) Math.sqrt(sum / samples.length);
        if (rms >= OPEN_THRESHOLD || (open && rms >= CLOSE_THRESHOLD)) {
            open = true;
            remainingFrames = HANGOVER_FRAMES;
        } else if (open && remainingFrames > 0) {
            remainingFrames--;
        } else {
            open = false;
        }
        if (!open) java.util.Arrays.fill(samples, (short) 0);
        return open ? rms : 0;
    }
}
