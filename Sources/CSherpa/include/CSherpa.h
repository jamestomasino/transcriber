#ifndef TRANSCRIBER_CSHERPA_H
#define TRANSCRIBER_CSHERPA_H

#include <stdint.h>

// ABI for SherpaOnnxSpeakerEmbeddingExtractorConfig in sherpa-onnx v1.13.8.
// Functions are looked up in the verified, downloaded shared library.
typedef struct {
    const char *model;
    int32_t num_threads;
    int32_t debug;
    const char *provider;
} SherpaSpeakerEmbeddingConfig;

#endif
