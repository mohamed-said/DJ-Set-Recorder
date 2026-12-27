#pragma once
#include <CoreAudio/CoreAudio.h>
#include <stdbool.h>
#include <stdint.h>

// Lock-free, single-producer single-consumer stereo capture buffer.
typedef struct RTCapture RTCapture;

typedef struct {
    uint64_t framesCaptured; // accepted into the buffer
    uint64_t framesDropped;  // lost because the buffer was full
    uint64_t framesMissing;  // lost before reaching us (device timeline jumped)
    uint64_t clippedSamples;
    uint64_t callbacks;      // only those that delivered audio on both channels
    uint64_t framesRead;     // taken out of the buffer
} RTStats;

// capacityFrames must be a power of two. left/right are zero-based channels.
RTCapture *_Nullable rt_create(uint32_t capacityFrames, uint32_t left, uint32_t right);
void rt_destroy(RTCapture *_Nonnull c);

// Core Audio IOProc; client data is an RTCapture. Never locks, allocates or does I/O.
OSStatus rt_ioproc(AudioObjectID device, const AudioTimeStamp *_Nonnull now,
                   const AudioBufferList *_Nonnull input, const AudioTimeStamp *_Nonnull inputTime,
                   AudioBufferList *_Nonnull output, const AudioTimeStamp *_Nonnull outputTime,
                   void *_Nullable client);

// Copies up to maxFrames of interleaved stereo. Returns frames copied.
uint32_t rt_read(RTCapture *_Nonnull c, float *_Nonnull dst, uint32_t maxFrames);
RTStats rt_stats(const RTCapture *_Nonnull c);
// Stop accepting audio for good, for example after the sample rate changes.
void rt_halt(RTCapture *_Nonnull c);
bool rt_is_halted(const RTCapture *_Nonnull c);
// Highest absolute sample since the previous call.
void rt_take_peaks(RTCapture *_Nonnull c, float *_Nonnull left, float *_Nonnull right);
