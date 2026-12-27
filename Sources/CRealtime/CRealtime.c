#include "CRealtime.h"
#include <math.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdlib.h>

struct RTCapture {
    float *data;
    uint32_t capacity, mask, left, right;
    _Atomic uint64_t writePos, readPos;
    _Atomic uint64_t dropped, missing, clipped, callbacks;
    _Atomic float peakL, peakR;
    _Atomic bool halted;
    // Only touched by the audio thread.
    double expectedTime;
    bool haveTime;
};

RTCapture *rt_create(uint32_t capacity, uint32_t left, uint32_t right) {
    if (capacity == 0 || (capacity & (capacity - 1))) return NULL;
    RTCapture *c = calloc(1, sizeof *c);
    if (!c) return NULL;
    c->data = malloc((size_t)capacity * 2 * sizeof(float));
    if (!c->data) { free(c); return NULL; }
    // Touch every page now so the audio thread never page-faults.
    for (size_t i = 0; i < (size_t)capacity * 2; i++) ((volatile float *)c->data)[i] = 0;
    c->capacity = capacity;
    c->mask = capacity - 1;
    c->left = left;
    c->right = right;
    return c;
}

void rt_destroy(RTCapture *c) { free(c->data); free(c); }

// A device may expose its channels in one interleaved buffer or several.
static const float *find_channel(const AudioBufferList *list, uint32_t ch, uint32_t *stride, uint32_t *frames) {
    for (uint32_t i = 0; i < list->mNumberBuffers; i++) {
        const AudioBuffer *b = &list->mBuffers[i];
        if (ch < b->mNumberChannels) {
            if (!b->mData) return NULL;
            *stride = b->mNumberChannels;
            *frames = b->mDataByteSize / (uint32_t)(sizeof(float) * b->mNumberChannels);
            return (const float *)b->mData + ch;
        }
        ch -= b->mNumberChannels;
    }
    return NULL;
}

static void raise_peak(_Atomic float *slot, float v) {
    float old = atomic_load_explicit(slot, memory_order_relaxed);
    while (v > old && !atomic_compare_exchange_weak_explicit(slot, &old, v, memory_order_relaxed, memory_order_relaxed)) {}
}

OSStatus rt_ioproc(AudioObjectID device, const AudioTimeStamp *now, const AudioBufferList *input,
                   const AudioTimeStamp *inputTime, AudioBufferList *output, const AudioTimeStamp *outputTime,
                   void *client) {
    RTCapture *c = client;
    if (atomic_load_explicit(&c->halted, memory_order_relaxed)) return noErr;
    uint32_t ls = 0, rs = 0, lf = 0, rf = 0;
    const float *l = find_channel(input, c->left, &ls, &lf);
    const float *r = find_channel(input, c->right, &rs, &rf);
    if (!l || !r) return noErr;
    uint32_t n = lf < rf ? lf : rf;
    if (n == 0) return noErr;
    // Counted only now, so that missing channels look like a stall and not like health.
    atomic_fetch_add_explicit(&c->callbacks, 1, memory_order_relaxed);

    if (inputTime->mFlags & kAudioTimeStampSampleTimeValid) {
        if (c->haveTime) {
            double jump = inputTime->mSampleTime - c->expectedTime;
            if (jump >= 1) atomic_fetch_add_explicit(&c->missing, (uint64_t)jump, memory_order_relaxed);
        }
        c->expectedTime = inputTime->mSampleTime + n;
        c->haveTime = true;
    }

    uint64_t w = atomic_load_explicit(&c->writePos, memory_order_relaxed);
    uint64_t rd = atomic_load_explicit(&c->readPos, memory_order_acquire);
    bool room = n <= c->capacity - (w - rd);
    float pl = 0, pr = 0;
    uint64_t clipped = 0;
    for (uint32_t i = 0; i < n; i++) {
        float a = l[(size_t)i * ls], b = r[(size_t)i * rs];
        if (room) {
            size_t at = (size_t)((w + i) & c->mask) * 2;
            c->data[at] = a;
            c->data[at + 1] = b;
        }
        float aa = fabsf(a), ab = fabsf(b);
        if (aa > pl) pl = aa;
        if (ab > pr) pr = ab;
        clipped += (aa >= 0.9999f) + (ab >= 0.9999f);
    }
    if (room) atomic_store_explicit(&c->writePos, w + n, memory_order_release);
    else atomic_fetch_add_explicit(&c->dropped, n, memory_order_relaxed);
    if (clipped) atomic_fetch_add_explicit(&c->clipped, clipped, memory_order_relaxed);
    raise_peak(&c->peakL, pl);
    raise_peak(&c->peakR, pr);
    return noErr;
}

uint32_t rt_read(RTCapture *c, float *dst, uint32_t maxFrames) {
    uint64_t r = atomic_load_explicit(&c->readPos, memory_order_relaxed);
    uint64_t w = atomic_load_explicit(&c->writePos, memory_order_acquire);
    uint32_t n = (w - r) < maxFrames ? (uint32_t)(w - r) : maxFrames;
    for (uint32_t i = 0; i < n; i++) {
        size_t at = (size_t)((r + i) & c->mask) * 2;
        dst[2 * (size_t)i] = c->data[at];
        dst[2 * (size_t)i + 1] = c->data[at + 1];
    }
    atomic_store_explicit(&c->readPos, r + n, memory_order_release);
    return n;
}

RTStats rt_stats(const RTCapture *c) {
    return (RTStats){
        .framesCaptured = atomic_load_explicit(&c->writePos, memory_order_relaxed),
        .framesDropped = atomic_load_explicit(&c->dropped, memory_order_relaxed),
        .framesMissing = atomic_load_explicit(&c->missing, memory_order_relaxed),
        .clippedSamples = atomic_load_explicit(&c->clipped, memory_order_relaxed),
        .callbacks = atomic_load_explicit(&c->callbacks, memory_order_relaxed),
        .framesRead = atomic_load_explicit(&c->readPos, memory_order_relaxed),
    };
}

void rt_halt(RTCapture *c) { atomic_store_explicit(&c->halted, true, memory_order_relaxed); }
bool rt_is_halted(const RTCapture *c) { return atomic_load_explicit(&c->halted, memory_order_relaxed); }

void rt_take_peaks(RTCapture *c, float *left, float *right) {
    *left = atomic_exchange_explicit(&c->peakL, 0, memory_order_relaxed);
    *right = atomic_exchange_explicit(&c->peakR, 0, memory_order_relaxed);
}
