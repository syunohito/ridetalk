#include <jni.h>
#include <opus.h>
#include <algorithm>
#include <cstdint>
#include <vector>

namespace {
constexpr opus_int32 kSampleRate = 16000;
constexpr int kChannels = 1;
constexpr int kFrameSamples = 320;
}

extern "C" JNIEXPORT jlong JNICALL
Java_com_ridetalk_android_OpusCodec_nativeCreateEncoder(JNIEnv *, jclass) {
    int error = OPUS_OK;
    OpusEncoder *encoder = opus_encoder_create(kSampleRate, kChannels, OPUS_APPLICATION_VOIP, &error);
    if (error != OPUS_OK || encoder == nullptr) return 0;
    opus_encoder_ctl(encoder, OPUS_SET_BITRATE(24000));
    opus_encoder_ctl(encoder, OPUS_SET_COMPLEXITY(5));
    opus_encoder_ctl(encoder, OPUS_SET_SIGNAL(OPUS_SIGNAL_VOICE));
    opus_encoder_ctl(encoder, OPUS_SET_INBAND_FEC(1));
    opus_encoder_ctl(encoder, OPUS_SET_PACKET_LOSS_PERC(12));
    opus_encoder_ctl(encoder, OPUS_SET_DTX(1));
    return reinterpret_cast<jlong>(encoder);
}

extern "C" JNIEXPORT void JNICALL
Java_com_ridetalk_android_OpusCodec_nativeDestroyEncoder(JNIEnv *, jclass, jlong handle) {
    if (handle != 0) opus_encoder_destroy(reinterpret_cast<OpusEncoder *>(handle));
}

extern "C" JNIEXPORT jbyteArray JNICALL
Java_com_ridetalk_android_OpusCodec_nativeEncode(JNIEnv *env, jclass, jlong handle, jshortArray pcm) {
    if (handle == 0 || env->GetArrayLength(pcm) < kFrameSamples) return nullptr;
    jshort *samples = env->GetShortArrayElements(pcm, nullptr);
    std::vector<unsigned char> encoded(400);
    const int length = opus_encode(
        reinterpret_cast<OpusEncoder *>(handle),
        reinterpret_cast<opus_int16 *>(samples),
        kFrameSamples,
        encoded.data(),
        static_cast<opus_int32>(encoded.size())
    );
    env->ReleaseShortArrayElements(pcm, samples, JNI_ABORT);
    if (length < 0) return nullptr;
    jbyteArray result = env->NewByteArray(length);
    env->SetByteArrayRegion(result, 0, length, reinterpret_cast<const jbyte *>(encoded.data()));
    return result;
}

extern "C" JNIEXPORT jlong JNICALL
Java_com_ridetalk_android_OpusCodec_nativeCreateDecoder(JNIEnv *, jclass) {
    int error = OPUS_OK;
    OpusDecoder *decoder = opus_decoder_create(kSampleRate, kChannels, &error);
    return error == OPUS_OK ? reinterpret_cast<jlong>(decoder) : 0;
}

extern "C" JNIEXPORT void JNICALL
Java_com_ridetalk_android_OpusCodec_nativeDestroyDecoder(JNIEnv *, jclass, jlong handle) {
    if (handle != 0) opus_decoder_destroy(reinterpret_cast<OpusDecoder *>(handle));
}

extern "C" JNIEXPORT jshortArray JNICALL
Java_com_ridetalk_android_OpusCodec_nativeDecode(
    JNIEnv *env,
    jclass,
    jlong handle,
    jbyteArray packet,
    jboolean useFec
) {
    if (handle == 0) return nullptr;
    std::vector<unsigned char> bytes;
    const unsigned char *data = nullptr;
    opus_int32 length = 0;
    if (packet != nullptr) {
        length = env->GetArrayLength(packet);
        bytes.resize(length);
        env->GetByteArrayRegion(packet, 0, length, reinterpret_cast<jbyte *>(bytes.data()));
        data = bytes.data();
    }
    std::vector<opus_int16> pcm(kFrameSamples);
    const int samples = opus_decode(
        reinterpret_cast<OpusDecoder *>(handle),
        data,
        length,
        pcm.data(),
        kFrameSamples,
        useFec ? 1 : 0
    );
    if (samples < 0) return nullptr;
    jshortArray result = env->NewShortArray(samples);
    env->SetShortArrayRegion(result, 0, samples, reinterpret_cast<const jshort *>(pcm.data()));
    return result;
}
