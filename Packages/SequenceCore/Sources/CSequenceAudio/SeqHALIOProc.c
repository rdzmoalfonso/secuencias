#include "CSequenceAudio.h"

#if defined(__APPLE__) && TARGET_OS_OSX

// Pure-C Core Audio HAL IOProc: runs directly on the macOS real-time audio thread
// with zero Swift runtime, zero ARC, zero Objective-C, zero allocations, and zero locks.
OSStatus seq_hal_io_proc(
    AudioObjectID inDevice,
    const AudioTimeStamp * _Nonnull inNow,
    const AudioBufferList * _Nonnull inInputData,
    const AudioTimeStamp * _Nonnull inInputTime,
    AudioBufferList * _Nonnull outOutputData,
    const AudioTimeStamp * _Nonnull inOutputTime,
    void * _Nullable inClientData
) {
    (void)inDevice;
    (void)inNow;
    (void)inInputData;
    (void)inInputTime;
    (void)inOutputTime;

    SeqEngine *engine = (SeqEngine *)inClientData;
    if (!engine || !outOutputData || outOutputData->mNumberBuffers == 0) {
        return noErr;
    }

    SeqChannelBuffer channel_views[SEQ_MAX_OUTPUT_CHANNELS];
    uint32_t total_channels = 0;
    uint32_t frame_count = 0;

    for (UInt32 b = 0; b < outOutputData->mNumberBuffers; b++) {
        const AudioBuffer *buf = &outOutputData->mBuffers[b];
        if (!buf->mData || buf->mNumberChannels == 0 || buf->mDataByteSize == 0) {
            continue;
        }

        uint32_t num_ch = (uint32_t)buf->mNumberChannels;
        uint32_t buf_frames = (uint32_t)(buf->mDataByteSize / (num_ch * (uint32_t)sizeof(float)));
        if (buf_frames == 0) {
            continue;
        }
        if (frame_count == 0 || buf_frames < frame_count) {
            frame_count = buf_frames;
        }

        float *base = (float *)buf->mData;
        for (uint32_t c = 0; c < num_ch; c++) {
            if (total_channels < SEQ_MAX_OUTPUT_CHANNELS) {
                channel_views[total_channels].data = base + c;
                channel_views[total_channels].stride = num_ch;
                total_channels++;
            }
        }
    }

    if (total_channels > 0 && frame_count > 0) {
        seq_engine_render(engine, channel_views, total_channels, frame_count);
    }

    return noErr;
}

#endif
