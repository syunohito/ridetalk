#ifndef OpusBridge_h
#define OpusBridge_h

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef void *RTOpusEncoderRef;
typedef void *RTOpusDecoderRef;

RTOpusEncoderRef rt_opus_encoder_create(
    int32_t sample_rate,
    int32_t channels,
    int32_t bitrate,
    int32_t *error
);

int32_t rt_opus_encode(
    RTOpusEncoderRef encoder,
    const int16_t *pcm,
    int32_t frame_size,
    uint8_t *output,
    int32_t maximum_bytes
);

void rt_opus_encoder_destroy(RTOpusEncoderRef encoder);

RTOpusDecoderRef rt_opus_decoder_create(
    int32_t sample_rate,
    int32_t channels,
    int32_t *error
);

int32_t rt_opus_decode(
    RTOpusDecoderRef decoder,
    const uint8_t *data,
    int32_t byte_count,
    int16_t *pcm,
    int32_t frame_size,
    int32_t decode_fec
);

void rt_opus_decoder_destroy(RTOpusDecoderRef decoder);
const char *rt_opus_error_string(int32_t error);

#ifdef __cplusplus
}
#endif

#endif
