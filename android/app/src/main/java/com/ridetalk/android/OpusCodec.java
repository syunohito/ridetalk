package com.ridetalk.android;

final class OpusCodec {
    static {
        System.loadLibrary("ridetalk_opus");
    }

    static final class Encoder implements AutoCloseable {
        private long handle = nativeCreateEncoder();

        Encoder() {
            if (handle == 0) throw new IllegalStateException("Opus encoder initialization failed");
        }

        synchronized byte[] encode(short[] pcm) {
            return nativeEncode(handle, pcm);
        }

        @Override public synchronized void close() {
            if (handle != 0) nativeDestroyEncoder(handle);
            handle = 0;
        }
    }

    static final class Decoder implements AutoCloseable {
        private long handle = nativeCreateDecoder();

        Decoder() {
            if (handle == 0) throw new IllegalStateException("Opus decoder initialization failed");
        }

        synchronized short[] decode(byte[] packet, boolean useFec) {
            return nativeDecode(handle, packet, useFec);
        }

        @Override public synchronized void close() {
            if (handle != 0) nativeDestroyDecoder(handle);
            handle = 0;
        }
    }

    private static native long nativeCreateEncoder();
    private static native void nativeDestroyEncoder(long handle);
    private static native byte[] nativeEncode(long handle, short[] pcm);
    private static native long nativeCreateDecoder();
    private static native void nativeDestroyDecoder(long handle);
    private static native short[] nativeDecode(long handle, byte[] packet, boolean useFec);

    private OpusCodec() {}
}
