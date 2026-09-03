#include "OpusBridge.h"
#include <opus/opus.h>

RTOpusEncoderRef rt_opus_encoder_create(
    int32_t sample_rate,
    int32_t channels,
    int32_t bitrate,
    int32_t *error
) {
    int opus_error = OPUS_OK;
    OpusEncoder *encoder = opus_encoder_create(
        sample_rate,
        channels,
        OPUS_APPLICATION_VOIP,
        &opus_error
    );

    if (encoder == NULL || opus_error != OPUS_OK) {
        if (error != NULL) {
            *error = opus_error;
        }
        return NULL;
    }

    int setting_error = opus_encoder_ctl(encoder, OPUS_SET_BITRATE(bitrate));
    if (setting_error == OPUS_OK) {
        setting_error = opus_encoder_ctl(encoder, OPUS_SET_COMPLEXITY(5));
    }
    if (setting_error == OPUS_OK) {
        setting_error = opus_encoder_ctl(encoder, OPUS_SET_SIGNAL(OPUS_SIGNAL_VOICE));
    }
    if (setting_error == OPUS_OK) {
        setting_error = opus_encoder_ctl(encoder, OPUS_SET_DTX(1));
    }
    if (setting_error == OPUS_OK) {
        setting_error = opus_encoder_ctl(encoder, OPUS_SET_INBAND_FEC(1));
    }
    if (setting_error == OPUS_OK) {
        setting_error = opus_encoder_ctl(encoder, OPUS_SET_PACKET_LOSS_PERC(10));
    }

    if (setting_error != OPUS_OK) {
        opus_encoder_destroy(encoder);
        if (error != NULL) {
            *error = setting_error;
        }
        return NULL;
    }

    if (error != NULL) {
        *error = OPUS_OK;
    }
    return encoder;
}

int32_t rt_opus_encode(
    RTOpusEncoderRef encoder,
    const int16_t *pcm,
    int32_t frame_size,
    uint8_t *output,
    int32_t maximum_bytes
) {
    if (encoder == NULL || pcm == NULL || output == NULL) {
        return OPUS_BAD_ARG;
    }
    return opus_encode((OpusEncoder *)encoder, pcm, frame_size, output, maximum_bytes);
}

void rt_opus_encoder_destroy(RTOpusEncoderRef encoder) {
    if (encoder != NULL) {
        opus_encoder_destroy((OpusEncoder *)encoder);
    }
}

RTOpusDecoderRef rt_opus_decoder_create(
    int32_t sample_rate,
    int32_t channels,
    int32_t *error
) {
    int opus_error = OPUS_OK;
    OpusDecoder *decoder = opus_decoder_create(sample_rate, channels, &opus_error);
    if (error != NULL) {
        *error = opus_error;
    }
    return opus_error == OPUS_OK ? decoder : NULL;
}

int32_t rt_opus_decode(
    RTOpusDecoderRef decoder,
    const uint8_t *data,
    int32_t byte_count,
    int16_t *pcm,
    int32_t frame_size,
    int32_t decode_fec
) {
    if (decoder == NULL || pcm == NULL) {
        return OPUS_BAD_ARG;
    }
    return opus_decode(
        (OpusDecoder *)decoder,
        data,
        byte_count,
        pcm,
        frame_size,
        decode_fec
    );
}

void rt_opus_decoder_destroy(RTOpusDecoderRef decoder) {
    if (decoder != NULL) {
        opus_decoder_destroy((OpusDecoder *)decoder);
    }
}

const char *rt_opus_error_string(int32_t error) {
    return opus_strerror(error);
}
