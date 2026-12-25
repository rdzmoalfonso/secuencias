#ifndef CSEQUENCE_AUDIO_H
#define CSEQUENCE_AUDIO_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __APPLE__
#include <TargetConditionals.h>
#if TARGET_OS_OSX
#include <CoreAudio/AudioHardware.h>
#endif
#endif

#ifdef __cplusplus
extern "C" {
#endif

#if defined(__clang__)
#pragma clang assume_nonnull begin
#endif

#define SEQ_SAMPLE_RATE 48000
#define SEQ_MAX_TRACKS 64
#define SEQ_MAX_OUTPUT_CHANNELS 64
#define SEQ_DESIGNED_OUTPUT_CHANNELS 32
#define SEQ_DECK_COUNT 2
#define SEQ_DEFAULT_RING_BUFFER_FRAMES 65536
#define SEQ_DEFAULT_RAMP_FRAMES 240
#define SEQ_DEFAULT_QUIESCENCE_TIMEOUT_MS 100
#define SEQ_MAX_TRACK_GAIN 8.0f
#define SEQ_MAX_MASTER_GAIN 2.0f

typedef struct SeqEngine SeqEngine;

typedef enum {
    SEQ_ERR_OK = 0,
    SEQ_ERR_INVALID_ARGUMENT = -1,
    SEQ_ERR_TOO_MANY_TRACKS = -2,
    SEQ_ERR_INVALID_TRIM = -3,
    SEQ_ERR_TRACK_INVALID = -4,
    SEQ_ERR_DECK_IS_ACTIVE = -5,
    SEQ_ERR_QUIESCENCE_TIMEOUT = -6
} SeqEngineErrorCode;

typedef enum {
    SEQ_READ_ERROR_NONE = 0,
    SEQ_READ_ERROR_UNEXPECTED_EOF = 1,
    SEQ_READ_ERROR_IO = 2
} SeqDiskReadErrorReason;

typedef enum {
    SEQ_TRANSPORT_STOPPED = 0,
    SEQ_TRANSPORT_PLAYING = 1,
    SEQ_TRANSPORT_PAUSED = 2,
    SEQ_TRANSPORT_PAUSING = 3,
    SEQ_TRANSPORT_STOPPING = 4
} SeqTransportState;

typedef enum {
    SEQ_ROUTE_UNASSIGNED = 0,
    SEQ_ROUTE_MONO = 1,
    SEQ_ROUTE_STEREO = 2
} SeqRouteMode;

typedef enum {
    SEQ_TRANSITION_WAIT_AT_NEXT = 0,
    SEQ_TRANSITION_CONTINUE_TO_NEXT = 1
} SeqTransitionMode;

typedef struct {
    float * _Nullable data;
    uint32_t stride;
} SeqChannelBuffer;

typedef struct {
    uint32_t ring_buffer_frames;
    uint32_t ramp_frames;
    uint32_t disk_chunk_frames;
} SeqEngineConfig;

typedef struct {
    const char * _Nullable file_path;
    const char * _Nullable track_name;
    uint32_t channel_count;
    SeqRouteMode route_mode;
    uint8_t route_left_channel_zero_based;
    uint8_t route_right_channel_zero_based;
    float target_gain;
    bool is_cue_signal;
} SeqTrackLoadSpec;

typedef struct {
    float track_peaks[SEQ_MAX_TRACKS];
    uint64_t track_clip_mask;
    uint32_t track_count;
    float master_peak;
    bool master_clip;
} SeqMeterSnapshot;

typedef struct {
    uint64_t underrun_count;
    uint64_t underrun_frames;
    uint64_t total_callbacks;
    uint64_t total_frames_rendered;
    uint32_t min_buffer_fill_frames;
    uint32_t buffer_capacity_frames;
    double last_callback_duration_us;
    double max_callback_duration_us;
    uint64_t disk_read_error_count;
    int32_t last_disk_read_error_deck;
    int32_t last_disk_read_error_track_index;
    SeqDiskReadErrorReason last_disk_read_error_reason;
    int32_t last_disk_read_error_errno;
    uint64_t deck_read_error_track_mask[SEQ_DECK_COUNT];
} SeqDiagnostics;

typedef struct {
    SeqTransportState transport_state;
    int32_t active_deck_index;
    int32_t preloaded_deck_index;
    int64_t current_frame;
    int64_t trim_start_frame;
    int64_t trim_end_frame;
    float musical_fade_gain;
    bool is_musical_fade_active;
    bool is_test_tone_active;
    uint64_t song_finished_count;
    uint64_t auto_advanced_count;
} SeqEngineSnapshot;

// Lifecycle
SeqEngine * _Nullable seq_engine_create(SeqEngineConfig config);
void seq_engine_destroy(SeqEngine * _Nullable engine);

// Output sample rate configuration (non-RT, called before starting audio output).
// At 48000 Hz the converter is completely bypassed (bit-for-bit passthrough).
// At any other supported rate (e.g. 44100 Hz), a single pre-allocated post-mix polyphase
// Kaiser-windowed sinc converter processes all output channels together with 0-sample skew.
int32_t seq_engine_configure_output_sample_rate(SeqEngine * _Nullable engine, uint32_t output_sample_rate_hz);
uint32_t seq_engine_get_output_sample_rate(SeqEngine * _Nullable engine);
bool seq_engine_is_resampling_active(SeqEngine * _Nullable engine);
void seq_engine_flush_resampler(SeqEngine * _Nullable engine);

// Real-time render callback (100% RT-safe: no allocs, no locks, no disk I/O, no logs, no ObjC/Swift/ARC)
void seq_engine_render(
    SeqEngine * _Nullable engine,
    const SeqChannelBuffer * _Nullable output_channels,
    uint32_t output_channel_count,
    uint32_t frame_count
);

#if defined(__APPLE__) && TARGET_OS_OSX
// Pure-C Core Audio HAL IOProc directly invoking seq_engine_render with zero Swift/ARC involvement.
OSStatus seq_hal_io_proc(
    AudioObjectID inDevice,
    const AudioTimeStamp * _Nonnull inNow,
    const AudioBufferList * _Nonnull inInputData,
    const AudioTimeStamp * _Nonnull inInputTime,
    AudioBufferList * _Nonnull outOutputData,
    const AudioTimeStamp * _Nonnull inOutputTime,
    void * _Nullable inClientData
);
#endif

// Deck loading and preloading (called from non-RT control thread)
int32_t seq_engine_load_deck(
    SeqEngine * _Nullable engine,
    int32_t deck_index,
    const SeqTrackLoadSpec * _Nullable tracks,
    uint32_t track_count,
    int64_t trim_start_frame,
    int64_t trim_end_frame,
    SeqTransitionMode transition_mode,
    bool activate_immediately,
    uint32_t stop_ramp_timeout_ms,
    int32_t * _Nullable out_failed_track_index,
    char * _Nullable error_buffer,
    size_t error_buffer_size
);

int32_t seq_engine_unload_deck(SeqEngine *engine, int32_t deck_index);
int32_t seq_engine_unload_inactive_deck(SeqEngine *engine, int32_t deck_index);
bool seq_engine_set_active_deck(SeqEngine *engine, int32_t deck_index);
void seq_engine_set_preloaded_deck(SeqEngine *engine, int32_t deck_index);
void seq_engine_set_deck_transition_mode(SeqEngine *engine, int32_t deck_index, SeqTransitionMode mode);
bool seq_engine_is_deck_loaded(SeqEngine *engine, int32_t deck_index);

// Waits on non-RT thread until the deck's latest seek/initial generation is prefilled by the disk thread.
bool seq_engine_wait_for_deck_prefill(SeqEngine *engine, int32_t deck_index, uint32_t timeout_ms);
bool seq_engine_is_deck_prefilled(SeqEngine *engine, int32_t deck_index);

// Transport controls (thread-safe, lock-free toward RT thread)
void seq_engine_play(SeqEngine *engine);
void seq_engine_pause(SeqEngine *engine);
void seq_engine_stop(SeqEngine *engine, bool immediate);
bool seq_engine_stop_and_wait_for_ramp(SeqEngine *engine, uint32_t timeout_ms);
void seq_engine_seek(SeqEngine *engine, int64_t target_frame);
void seq_engine_set_musical_fade(SeqEngine *engine, float target_gain, double duration_seconds);
void seq_engine_restore_musical_fade_after_silence(SeqEngine *engine);

// Track parameters on a specific deck (thread-safe, lock-free)
void seq_engine_set_track_gain(SeqEngine *engine, int32_t deck_index, uint32_t track_index, float target_gain);
void seq_engine_set_track_route(
    SeqEngine *engine,
    int32_t deck_index,
    uint32_t track_index,
    SeqRouteMode mode,
    uint8_t left_channel_zero_based,
    uint8_t right_channel_zero_based
);
void seq_engine_set_track_cue_signal(SeqEngine *engine, int32_t deck_index, uint32_t track_index, bool is_cue_signal);

// Master fader (affects all output channels, thread-safe, lock-free)
void seq_engine_set_master_gain(SeqEngine *engine, float target_gain);
float seq_engine_get_master_gain(SeqEngine *engine);

// Lock-free atomic post-fader peak & clip metering (UI reads <= 30 fps)
void seq_engine_set_metering_enabled(SeqEngine *engine, bool enabled);
bool seq_engine_is_metering_enabled(SeqEngine *engine);
SeqMeterSnapshot seq_engine_consume_meters(SeqEngine *engine);
void seq_engine_clear_track_clip(SeqEngine *engine, int32_t deck_index, uint32_t track_index);
void seq_engine_clear_master_clip(SeqEngine *engine);
void seq_engine_clear_all_clips(SeqEngine *engine);

// Low-level output test tone (automatically blocked during playback)
bool seq_engine_start_test_tone(
    SeqEngine *engine,
    uint8_t channel_zero_based,
    float frequency_hz,
    float amplitude,
    uint64_t duration_frames
);
void seq_engine_stop_test_tone(SeqEngine *engine);

// State & diagnostics inspection
SeqEngineSnapshot seq_engine_get_snapshot(SeqEngine *engine);
SeqDiagnostics seq_engine_get_diagnostics(SeqEngine *engine);
void seq_engine_reset_diagnostics(SeqEngine *engine);
void seq_engine_get_track_read_error(
    SeqEngine *engine,
    int32_t deck_index,
    uint32_t track_index,
    SeqDiskReadErrorReason * _Nullable out_reason,
    int32_t * _Nullable out_errno
);

// Track alignment inspection helper (returns active bank read position for a given track)
int64_t seq_engine_get_track_timeline_frame(SeqEngine *engine, int32_t deck_index, uint32_t track_index);

// Quiescence configuration and verification helpers (non-RT)
void seq_engine_set_quiescence_timeout_ms(SeqEngine *engine, uint32_t timeout_ms);
bool seq_engine_deck_has_allocated_buffers(SeqEngine *engine, int32_t deck_index);
void seq_engine_debug_enter_render_epoch(SeqEngine *engine);
void seq_engine_debug_exit_render_epoch(SeqEngine *engine);

#if defined(__clang__)
#pragma clang assume_nonnull end
#endif

#ifdef __cplusplus
}
#endif

#endif // CSEQUENCE_AUDIO_H
