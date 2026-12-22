#include "AudioDSP.h"
#include <math.h>
#include <stdbool.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

// The producer never overwrites an unread frame, even when the device goes away.
// Only the render thread can skip backlog, while both channels are faded to zero.
enum { capacity = 32768, mask = capacity - 1, ramp = 144, rate = 48000 };
typedef struct { int16_t l, r; } Stereo;

struct HGBuffer {
    _Atomic uint64_t written;
    _Atomic bool full;
    _Atomic float targetGain;
    _Atomic uint64_t consumed;
    _Atomic uint64_t underruns, resyncs;
    uint32_t target, reserve, protection;
    double phase, step;
    float gain, envelope;
    bool primed, resync;
    Stereo previous;
    Stereo samples[capacity];
};

HGBuffer *hg_create(float gain, uint32_t targetFrames, uint32_t reserveFrames) {
    HGBuffer *b = calloc(1, sizeof(*b));
    if (!b) return NULL;
    atomic_init(&b->written, 0);
    atomic_init(&b->consumed, 0);
    atomic_init(&b->underruns, 0);
    atomic_init(&b->resyncs, 0);
    atomic_init(&b->full, false);
    atomic_init(&b->targetGain, gain);
    b->target = targetFrames < 960 ? 960 : (targetFrames > 4800 ? 4800 : targetFrames);
    b->reserve = reserveFrames > 2304 ? 2304 : reserveFrames;
    // The guest mixer starts before the feed, often with ~10 s of silence.
    // Keep the existing reserve through the first fullscreen round trip.
    // Steady-state latency and recovery after a later stall are unchanged.
    b->protection = 32 * rate;
    b->gain = gain;
    b->step = 1;
    return b;
}

void hg_destroy(HGBuffer *b) { free(b); }
void hg_gain(HGBuffer *b, float gain) { atomic_store_explicit(&b->targetGain, gain, memory_order_relaxed); }

HGStats hg_stats(const HGBuffer *b) {
    uint64_t r = atomic_load(&b->consumed);
    uint64_t w = atomic_load(&b->written);
    return (HGStats){w, atomic_load(&b->underruns), atomic_load(&b->resyncs), (uint32_t)(w - r)};
}

void hg_write(HGBuffer *b, const void *bytes, size_t byteCount) {
    if (!bytes || byteCount == 0 || byteCount % sizeof(Stereo) != 0) return;
    size_t n = byteCount / sizeof(Stereo);
    // A packet has already been lost. Wait for the consumer to fade out and
    // release all pre-gap audio before admitting any post-gap packets.
    if (n > capacity || atomic_load_explicit(&b->full, memory_order_acquire)) return;
    uint64_t w = atomic_load_explicit(&b->written, memory_order_relaxed);
    uint64_t r = atomic_load_explicit(&b->consumed, memory_order_acquire);
    if (n > capacity - (w - r)) {
        atomic_store(&b->full, true);
        return;
    }
    size_t start = w & mask;
    size_t first = n < capacity - start ? n : capacity - start;
    memcpy(b->samples + start, bytes, first * sizeof(Stereo));
    if (first < n) memcpy(b->samples, (const char *)bytes + first * sizeof(Stereo), (n - first) * sizeof(Stereo));
    atomic_store_explicit(&b->written, w + n, memory_order_release);
}

// Cubic interpolation maintains treble better than averaging adjacent samples.
// Use one fractional clock for both channels so stereo phase cannot drift apart.
static inline float interpolate(float a, float b, float c, float d, float t) {
    return b + 0.5f * t * ((c - a) + t * ((2*a - 5*b + 4*c - d) + t * (3*(b-c) + d-a)));
}

static inline float limit(float x) {
    if (fabsf(x) <= 0.95f) return x;
    return copysignf(0.95f + 0.05f * tanhf((fabsf(x) - 0.95f) * 20), x);
}

void hg_render(HGBuffer *b, float *left, float *right, size_t frames) {
    if (!frames) return;
    bool overflow = atomic_load_explicit(&b->full, memory_order_acquire);
    uint64_t w = atomic_load_explicit(&b->written, memory_order_acquire);
    uint64_t r = atomic_load_explicit(&b->consumed, memory_order_relaxed);
    uint64_t available = w - r;
    // A cold Android boot and the first player rotation can stall the mixer
    // for several 1024-frame packets. Keep headroom during startup and after
    // a near-dropout. Then ease back to normal latency via the clock servo
    // below, never by dropping audio or inserting gaps in a running stream.
    if (b->primed && available < frames + 1024 && b->target >= frames + 1536) {
        b->protection = 20 * rate;
    }
    uint64_t base = b->target + (b->protection ? b->reserve : 0);
    if (b->primed && b->protection) {
        b->protection = frames >= b->protection ? 0 : b->protection - (uint32_t)frames;
    }
    // Allow large device callbacks (AirPlay, aggregate devices) without starving
    // on every pull. Guard against unreasonable hardware block sizes.
    uint64_t target = base + (frames > 8192 ? 8192 : frames) / 2;
    if (frames <= 16384 && target < frames + 512) target = frames + 512;
    if (overflow || available > target + rate / 8) b->resync = true;
    if (!b->primed && available >= target) {
        b->primed = true;
        b->previous = b->samples[r & mask];
    }
    if (!b->primed && !overflow) {
        memset(left, 0, frames * sizeof(float));
        memset(right, 0, frames * sizeof(float));
        return;
    }

    // Low-pass occupancy error; ignore small fluctuations inside a packet.
    double error = (double)available - target;
    error = copysign(fmax(0, fabs(error) - 160), error);
    double desired = 1 + fmax(-0.006, fmin(0.006, error / 160000.0));
    b->step += (desired - b->step) * fmin(1.0, frames / (0.45 * rate));
    float gain = atomic_load_explicit(&b->targetGain, memory_order_relaxed);
    for (size_t i = 0; i < frames; ++i) {
        if (b->resync && b->envelope <= 0) {
            if (overflow) {
                memset(left + i, 0, (frames - i) * sizeof(float));
                memset(right + i, 0, (frames - i) * sizeof(float));
                b->primed = b->resync = false;
                b->phase = 0;
                b->step = 1;
                atomic_fetch_add(&b->resyncs, 1);
                atomic_store_explicit(&b->consumed, w, memory_order_release);
                atomic_store_explicit(&b->full, false, memory_order_release);
                return;
            }
            if (w - r > target) r = w - target;
            b->previous = b->samples[r & mask];
            b->phase = 0;
            b->step = 1;
            b->resync = false;
            atomic_fetch_add(&b->resyncs, 1);
        }
        if (w - r < 3) {
            // The final samples were faded while there was still real audio.
            // Never play stale samples from the previous stream on re-prime.
            memset(left + i, 0, (frames - i) * sizeof(float));
            memset(right + i, 0, (frames - i) * sizeof(float));
            r = w;
            b->primed = false;
            b->phase = b->envelope = 0;
            b->step = 1;
            b->protection = 20 * rate;
            atomic_fetch_add(&b->underruns, 1);
            break;
        }
        const Stereo p = b->previous, x = b->samples[r & mask];
        const Stereo y = b->samples[(r+1) & mask], z = b->samples[(r+2) & mask];
        const float frac = (float)b->phase;
        b->gain += (gain - b->gain) * 0.005f;
        if (fabsf(b->gain - gain) < 1e-6f) b->gain = gain;
        bool fading = b->resync || w - r <= ramp + 5;
        b->envelope = fmaxf(0, fminf(1, b->envelope + (fading ? -1.f : 1.f) / ramp));
        float amp = b->gain * b->envelope / 32768.f;
        left[i]  = limit(interpolate(p.l, x.l, y.l, z.l, frac) * amp);
        right[i] = limit(interpolate(p.r, x.r, y.r, z.r, frac) * amp);
        b->phase += b->step;
        uint64_t advance = (uint64_t)b->phase;
        if (advance) {
            r += advance;
            b->previous = b->samples[(r-1) & mask];
            b->phase -= advance;
        }
    }
    atomic_store_explicit(&b->consumed, r, memory_order_release);
}
