#pragma once
#include <stdint.h>
#include <stddef.h>

typedef struct HGBuffer HGBuffer;
typedef struct {
    uint64_t received, underruns, resyncs;
    uint32_t available;
} HGStats;

// Each stream owns one producer and one Core Audio consumer. No concurrent reset.
HGBuffer *hg_create(float gain, uint32_t targetFrames, uint32_t reserveFrames);
void hg_destroy(HGBuffer *ring);
void hg_gain(HGBuffer *ring, float gain);
HGStats hg_stats(const HGBuffer *ring);
void hg_write(HGBuffer *ring, const void *bytes, size_t byteCount);
void hg_render(HGBuffer *ring, float *left, float *right, size_t frames);
