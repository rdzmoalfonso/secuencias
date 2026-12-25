#include "CSequenceAudio.h"

#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>

#ifdef __APPLE__
#include <mach/mach_time.h>
#include <pthread/qos.h>
#endif

#if defined(__ARM_NEON) || defined(__aarch64__)
#include <arm_neon.h>
#define SEQ_HAS_NEON 1
#else
#define SEQ_HAS_NEON 0
#endif

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

#define SEQ_BANK_COUNT 2
#define SEQ_RENDER_SUBBLOCK_FRAMES 256
#define SEQ_DEFAULT_DISK_CHUNK_FRAMES 16384
#define SEQ_TWO_PI 6.28318530717958647692

// Single post-mix polyphase Kaiser-windowed sinc resampler (100% RT-safe, pre-allocated)
#define SEQ_RESAMPLER_TAPS 128u
#define SEQ_RESAMPLER_HALF 64u
#define SEQ_RESAMPLER_CHUNK_IN 256u
#define SEQ_RESAMPLER_HIST_STRIDE 448u
#define SEQ_RESAMPLER_MAX_PHASES 512u
#define SEQ_RESAMPLER_KAISER_BETA 10.0
#define SEQ_MIN_OUTPUT_SAMPLE_RATE 8000u
#define SEQ_MAX_OUTPUT_SAMPLE_RATE 384000u

typedef enum {
    SEQ_DECK_EMPTY = 0,
    SEQ_DECK_PRELOADED = 1,
    SEQ_DECK_ACTIVE = 2,
    SEQ_DECK_RETIRING = 3
} SeqDeckState;

typedef enum {
    SEQ_BANK_FREE = 0,
    SEQ_BANK_FILLING = 1,
    SEQ_BANK_READY = 2,
    SEQ_BANK_ACTIVE = 3
} SeqBankState;

// Lock-free float atomic helpers backed by 32-bit integer atomics.
static inline uint32_t seq_float_to_bits(float v) {
    uint32_t bits = 0;
    memcpy(&bits, &v, sizeof(bits));
    return bits;
}

static inline float seq_bits_to_float(uint32_t bits) {
    float v = 0.0f;
    memcpy(&v, &bits, sizeof(v));
    return v;
}

static inline float seq_atomic_load_float(const atomic_uint_fast32_t *a) {
    return seq_bits_to_float((uint32_t)atomic_load_explicit((atomic_uint_fast32_t *)a, memory_order_relaxed));
}

static inline void seq_atomic_store_float(atomic_uint_fast32_t *a, float v) {
    atomic_store_explicit(a, (uint_fast32_t)seq_float_to_bits(v), memory_order_relaxed);
}

static inline uint32_t seq_pack_route(SeqRouteMode mode, uint8_t left_ch, uint8_t right_ch) {
    return ((uint32_t)(mode & 0xFFu))
        | (((uint32_t)left_ch) << 8)
        | (((uint32_t)right_ch) << 16);
}

static inline void seq_unpack_route(uint32_t packed, SeqRouteMode *mode, uint8_t *left_ch, uint8_t *right_ch) {
    *mode = (SeqRouteMode)(packed & 0xFFu);
    *left_ch = (uint8_t)((packed >> 8) & 0xFFu);
    *right_ch = (uint8_t)((packed >> 16) & 0xFFu);
}

static inline uint32_t seq_next_power_of_two(uint32_t v) {
    if (v <= 1024u) {
        return 1024u;
    }
    v--;
    v |= v >> 1;
    v |= v >> 2;
    v |= v >> 4;
    v |= v >> 8;
    v |= v >> 16;
    v++;
    return v;
}

static inline float seq_clampf(float v, float lo, float hi) {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

static inline float seq_slew(float current, float target, float max_step) {
    float diff = target - current;
    if (diff > max_step) {
        return current + max_step;
    }
    if (diff < -max_step) {
        return current - max_step;
    }
    return target;
}

typedef struct {
    float *buffer; // interleaved Float32 samples: capacity_frames * channel_count
    atomic_uint_fast64_t read_pos;
    atomic_uint_fast64_t write_pos;
    atomic_bool reached_eof;
} SeqTrackBank;

typedef struct {
    int fd;
    uint32_t channel_count;
    int64_t data_offset_bytes;
    int64_t total_frames;

    atomic_uint_fast32_t packed_route; // desired packed route (control -> RT)
    atomic_bool is_cue_signal;
    uint32_t active_packed_route;      // owned exclusively by RT audio thread
    bool active_is_cue_signal;         // owned exclusively by RT audio thread
    atomic_uint_fast32_t target_gain_bits;
    float current_gain;                // owned exclusively by RT audio thread

    // Lock-free post-fader peak & clip metering (RT producer -> UI consumer)
    atomic_uint_fast32_t peak_bits;
    atomic_bool clip_latched;

    // Disk read error state (written only by disk reader thread, read by control thread)
    atomic_int read_error_reason; // SeqDiskReadErrorReason
    atomic_int read_error_errno;

    SeqTrackBank banks[SEQ_BANK_COUNT];
} SeqTrackSlot;

typedef struct {
    int fd;
    uint32_t channel_count;
    int64_t data_offset_bytes;
    int64_t total_frames;
    uint32_t packed_route;
    bool is_cue_signal;
    float target_gain;
    float *bank_buffers[SEQ_BANK_COUNT];
} SeqStagedTrack;

typedef struct {
    atomic_int state; // SeqBankState
    atomic_uint_fast32_t generation;
    atomic_int_fast64_t start_frame;
} SeqDeckBankMeta;

typedef struct {
    atomic_int state; // SeqDeckState
    uint32_t track_count;
    int64_t trim_start_frame;
    int64_t trim_end_frame;
    atomic_int transition_mode; // SeqTransitionMode

    atomic_uint_fast32_t requested_generation;
    atomic_int_fast64_t seek_target_frame;

    // Owned by RT audio thread (atomic so control/diagnostics can read safely)
    atomic_int active_bank; // -1, 0, or 1
    atomic_uint_fast32_t active_generation;
    atomic_int_fast64_t current_frame;

    // Disk reader error bitmask (bit t = track t failed reading; never touched by RT thread)
    atomic_uint_fast64_t read_error_track_mask;

    SeqDeckBankMeta bank_meta[SEQ_BANK_COUNT];
    SeqTrackSlot tracks[SEQ_MAX_TRACKS];
} SeqDeck;

typedef struct {
    // Configured on control thread under quiescence before audio starts
    uint32_t output_sample_rate;
    bool active;
    uint64_t ratio_p; // reduced numerator: 48000 / gcd(48000, output_rate)
    uint64_t ratio_q; // reduced denominator: output_rate / gcd(48000, output_rate)
    uint32_t num_phases;
    bool use_exact_phases;

    // Pre-allocated once in seq_engine_create (zero RT allocations)
    float *coeffs;  // (SEQ_RESAMPLER_MAX_PHASES + 1) * SEQ_RESAMPLER_TAPS floats (16-byte aligned)
    float *history; // SEQ_MAX_OUTPUT_CHANNELS * SEQ_RESAMPLER_HIST_STRIDE floats (16-byte aligned)

    // RT-thread-only streaming state
    uint32_t read_idx;
    uint32_t write_idx;
    uint64_t frac_num; // exact rational phase in [0, ratio_q - 1]
    uint32_t drain_zeros_remaining;
    uint32_t non_zero_countdown[SEQ_MAX_OUTPUT_CHANNELS];
} SeqResampler;

struct SeqEngine {
    uint32_t ring_buffer_frames;
    uint32_t ring_buffer_mask;
    uint32_t ramp_frames;
    uint32_t disk_chunk_frames;

    // Deck ownership
    SeqDeck decks[SEQ_DECK_COUNT];
    atomic_int active_deck_index;    // -1, 0, or 1
    atomic_int preloaded_deck_index; // -1, 0, or 1

    // Transport control (control -> RT)
    atomic_int desired_transport; // SeqTransportState (STOPPED, PLAYING, PAUSED)
    atomic_bool immediate_stop_flag;

    // Transport runtime (RT -> control)
    atomic_int actual_transport; // SeqTransportState
    float transport_gain;        // owned exclusively by RT audio thread
    bool gains_need_snap;        // owned exclusively by RT audio thread

    // Musical fade-out (leaves click & guide unaffected)
    atomic_uint_fast32_t musical_fade_target_bits;
    atomic_uint_fast32_t musical_fade_step_bits;
    atomic_uint_fast32_t musical_fade_current_bits;
    atomic_bool musical_fade_snap_flag;
    atomic_bool restore_musical_fade_when_silent;
    float musical_fade_current; // owned exclusively by RT audio thread

    // Master fader (affects all output channels) & metering toggle
    atomic_uint_fast32_t master_target_gain_bits;
    float master_current_gain; // owned exclusively by RT audio thread
    atomic_bool metering_enabled;
    atomic_uint_fast32_t master_peak_bits;
    atomic_bool master_clip_latched;

    // Low-level test tone (only active when not playing)
    atomic_bool test_tone_enabled;
    atomic_uint_fast32_t test_tone_channel;
    atomic_uint_fast32_t test_tone_freq_bits;
    atomic_uint_fast32_t test_tone_amp_bits;
    atomic_uint_fast64_t test_tone_remaining_frames;
    double test_tone_phase; // owned exclusively by RT audio thread
    float test_tone_gain;   // owned exclusively by RT audio thread

    // Song transition counters (RT -> control)
    atomic_uint_fast64_t song_finished_count;
    atomic_uint_fast64_t auto_advanced_count;

    // Diagnostics (RT -> control)
    atomic_uint_fast64_t underrun_count;
    atomic_uint_fast64_t underrun_frames;
    atomic_uint_fast64_t total_callbacks;
    atomic_uint_fast64_t total_frames_rendered;
    atomic_uint_fast32_t min_buffer_fill_frames;
    atomic_uint_fast64_t last_callback_ns;
    atomic_uint_fast64_t max_callback_ns;
    double mach_ns_per_tick;

    // Disk read error diagnostics (disk reader thread -> control thread, NEVER touched by RT callback)
    atomic_uint_fast64_t disk_read_error_count;
    atomic_int last_disk_read_error_deck;
    atomic_int last_disk_read_error_track_index;
    atomic_int last_disk_read_error_reason; // SeqDiskReadErrorReason
    atomic_int last_disk_read_error_errno;

    // Render epoch counter (odd = inside callback, even = outside) for safe teardown
    atomic_uint_fast64_t render_epoch;
    atomic_uint_fast32_t quiescence_timeout_ms;

    // Single post-mix sample rate converter (bypassed completely at 48000 Hz)
    SeqResampler resampler;
    atomic_uint_fast32_t configured_output_sample_rate;
    atomic_bool resampler_flush_requested;

    // Disk reader thread synchronization (NEVER touched by RT audio thread!)
    pthread_t disk_thread;
    bool disk_thread_started;
    pthread_mutex_t disk_mutex;
    pthread_cond_t disk_cond;
    pthread_cond_t prefill_cond;
    bool disk_should_exit;
};

// ============================================================================
// WAV Header Parser (non-RT, called when loading a song deck)
// ============================================================================

static uint16_t seq_read_le16(const uint8_t *p) {
    return (uint16_t)p[0] | ((uint16_t)p[1] << 8);
}

static uint32_t seq_read_le32(const uint8_t *p) {
    return (uint32_t)p[0]
        | ((uint32_t)p[1] << 8)
        | ((uint32_t)p[2] << 16)
        | ((uint32_t)p[3] << 24);
}

static bool seq_pread_exact(int fd, void *buf, size_t count, off_t offset) {
    uint8_t *dst = (uint8_t *)buf;
    size_t done = 0;
    while (done < count) {
        ssize_t n = pread(fd, dst + done, count - done, offset + (off_t)done);
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) {
            return false;
        }
        done += (size_t)n;
    }
    return true;
}

static bool seq_parse_pcm48k_wav(
    int fd,
    uint32_t *out_channels,
    int64_t *out_data_offset,
    int64_t *out_total_frames,
    char *err_buf,
    size_t err_size
) {
    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size < 44) {
        if (err_buf && err_size > 0) {
            snprintf(err_buf, err_size, "Archivo WAV demasiado pequeño o ilegible.");
        }
        return false;
    }

    uint8_t riff[12];
    if (!seq_pread_exact(fd, riff, sizeof(riff), 0)
        || memcmp(riff, "RIFF", 4) != 0
        || memcmp(riff + 8, "WAVE", 4) != 0) {
        if (err_buf && err_size > 0) {
            snprintf(err_buf, err_size, "Cabecera RIFF/WAVE inválida.");
        }
        return false;
    }

    bool found_fmt = false;
    bool found_data = false;
    uint16_t audio_format = 0;
    uint16_t channels = 0;
    uint32_t sample_rate = 0;
    uint16_t bits_per_sample = 0;
    int64_t data_offset = 0;
    int64_t data_size = 0;

    int64_t offset = 12;
    int64_t file_size = (int64_t)st.st_size;

    while (offset + 8 <= file_size) {
        uint8_t chunk_hdr[8];
        if (!seq_pread_exact(fd, chunk_hdr, 8, (off_t)offset)) {
            break;
        }
        uint32_t chunk_size = seq_read_le32(chunk_hdr + 4);
        int64_t chunk_body = offset + 8;

        if (memcmp(chunk_hdr, "fmt ", 4) == 0) {
            if (chunk_size < 16 || chunk_body + 16 > file_size) {
                if (err_buf && err_size > 0) {
                    snprintf(err_buf, err_size, "Bloque fmt inválido en archivo WAV.");
                }
                return false;
            }
            uint8_t fmt[40];
            size_t to_read = chunk_size < sizeof(fmt) ? (size_t)chunk_size : sizeof(fmt);
            if (!seq_pread_exact(fd, fmt, to_read, (off_t)chunk_body)) {
                return false;
            }
            audio_format = seq_read_le16(fmt + 0);
            channels = seq_read_le16(fmt + 2);
            sample_rate = seq_read_le32(fmt + 4);
            bits_per_sample = seq_read_le16(fmt + 14);
            if (audio_format == 0xFFFEu && to_read >= 40) {
                // WAVE_FORMAT_EXTENSIBLE: check IEEE Float SubFormat GUID first 2 bytes == 3
                uint16_t subformat = seq_read_le16(fmt + 24);
                audio_format = subformat;
            }
            found_fmt = true;
        } else if (memcmp(chunk_hdr, "data", 4) == 0) {
            data_offset = chunk_body;
            int64_t available = file_size - chunk_body;
            data_size = ((int64_t)chunk_size <= available) ? (int64_t)chunk_size : available;
            found_data = true;
            if (found_fmt) {
                break;
            }
        }

        int64_t padded_size = (int64_t)chunk_size + ((chunk_size & 1u) ? 1 : 0);
        if (padded_size < 0 || chunk_body + padded_size <= offset) {
            break;
        }
        offset = chunk_body + padded_size;
    }

    if (!found_fmt || !found_data) {
        if (err_buf && err_size > 0) {
            snprintf(err_buf, err_size, "El archivo WAV no contiene bloques fmt/data válidos.");
        }
        return false;
    }

    if (audio_format != 3u || bits_per_sample != 32u) {
        if (err_buf && err_size > 0) {
            snprintf(err_buf, err_size, "La pista debe ser PCM IEEE Float de 32 bits (formato=%u, bits=%u).", audio_format, bits_per_sample);
        }
        return false;
    }

    if (sample_rate != (uint32_t)SEQ_SAMPLE_RATE) {
        if (err_buf && err_size > 0) {
            snprintf(err_buf, err_size, "La pista está a %u Hz y se requieren 48000 Hz.", sample_rate);
        }
        return false;
    }

    if (channels < 1u || channels > 2u) {
        if (err_buf && err_size > 0) {
            snprintf(err_buf, err_size, "Número de canales no soportado (%u); solo mono o estéreo.", channels);
        }
        return false;
    }

    int64_t bytes_per_frame = (int64_t)channels * (int64_t)sizeof(float);
    *out_channels = channels;
    *out_data_offset = data_offset;
    *out_total_frames = data_size / bytes_per_frame;
    return true;
}

// ============================================================================
// Disk Reader Thread (non-RT)
// ============================================================================

static void seq_record_disk_read_error(
    SeqEngine *engine,
    SeqDeck *deck,
    int deck_idx,
    uint32_t track_idx,
    SeqDiskReadErrorReason reason,
    int err_no
) {
    SeqTrackSlot *track = &deck->tracks[track_idx];
    atomic_store_explicit(&track->read_error_reason, (int)reason, memory_order_relaxed);
    atomic_store_explicit(&track->read_error_errno, err_no, memory_order_relaxed);

    atomic_store_explicit(&engine->last_disk_read_error_deck, deck_idx, memory_order_relaxed);
    atomic_store_explicit(&engine->last_disk_read_error_track_index, (int)track_idx, memory_order_relaxed);
    atomic_store_explicit(&engine->last_disk_read_error_reason, (int)reason, memory_order_relaxed);
    atomic_store_explicit(&engine->last_disk_read_error_errno, err_no, memory_order_relaxed);

    if (track_idx < 64u) {
        atomic_fetch_or_explicit(&deck->read_error_track_mask, ((uint_fast64_t)1u) << track_idx, memory_order_release);
    }
    atomic_fetch_add_explicit(&engine->disk_read_error_count, 1u, memory_order_release);
}

static void seq_disk_read_into_bank(
    SeqEngine *engine,
    SeqDeck *deck,
    int deck_idx,
    int bank_idx,
    int64_t start_frame,
    uint32_t max_frames_per_track
) {
    const uint32_t cap = engine->ring_buffer_frames;
    const uint32_t mask = engine->ring_buffer_mask;
    const uint32_t track_count = deck->track_count;

    for (uint32_t t = 0; t < track_count; t++) {
        SeqTrackSlot *track = &deck->tracks[t];
        SeqTrackBank *bank = &track->banks[bank_idx];
        if (!bank->buffer || track->fd < 0) {
            atomic_store_explicit(&bank->reached_eof, true, memory_order_release);
            continue;
        }

        if (atomic_load_explicit(&bank->reached_eof, memory_order_relaxed)) {
            continue;
        }

        uint64_t r = atomic_load_explicit(&bank->read_pos, memory_order_acquire);
        uint64_t w = atomic_load_explicit(&bank->write_pos, memory_order_relaxed);
        uint64_t used = (w >= r) ? (w - r) : 0;
        if (used >= cap) {
            continue;
        }
        uint64_t free_frames = (uint64_t)cap - used;
        uint32_t to_read = (free_frames < (uint64_t)max_frames_per_track)
            ? (uint32_t)free_frames
            : max_frames_per_track;

        if (to_read == 0) {
            continue;
        }

        int64_t file_frame = start_frame + (int64_t)w;
        int64_t effective_end = deck->trim_end_frame;

        if (file_frame >= effective_end) {
            atomic_store_explicit(&bank->reached_eof, true, memory_order_release);
            continue;
        }

        int64_t remaining_in_file = effective_end - file_frame;
        bool hits_eof = false;
        if ((int64_t)to_read >= remaining_in_file) {
            to_read = (uint32_t)remaining_in_file;
            hits_eof = true;
        }

        uint32_t ch = track->channel_count;
        size_t bytes_per_frame = (size_t)ch * sizeof(float);

        uint32_t frames_done = 0;
        SeqDiskReadErrorReason error_reason = SEQ_READ_ERROR_NONE;
        int error_errno = 0;

        while (frames_done < to_read) {
            uint32_t ring_index = (uint32_t)((w + frames_done) & (uint64_t)mask);
            uint32_t contiguous = cap - ring_index;
            uint32_t chunk = to_read - frames_done;
            if (chunk > contiguous) {
                chunk = contiguous;
            }

            off_t file_offset = (off_t)(track->data_offset_bytes + (file_frame + (int64_t)frames_done) * (int64_t)bytes_per_frame);
            float *dst = bank->buffer + ((size_t)ring_index * ch);
            size_t bytes_needed = (size_t)chunk * bytes_per_frame;

            uint8_t *dst_bytes = (uint8_t *)dst;
            size_t bytes_read = 0;
            bool read_aborted = false;
            while (bytes_read < bytes_needed) {
                ssize_t n = pread(track->fd, dst_bytes + bytes_read, bytes_needed - bytes_read, file_offset + (off_t)bytes_read);
                if (n < 0) {
                    if (errno == EINTR) continue;
                    error_errno = errno;
                    error_reason = SEQ_READ_ERROR_IO;
                    // On I/O error, zero-fill remainder so we never play garbage memory.
                    memset(dst_bytes + bytes_read, 0, bytes_needed - bytes_read);
                    read_aborted = true;
                    break;
                }
                if (n == 0) {
                    // Reached physical EOF before deck->trim_end_frame: unexpected truncation!
                    error_errno = 0;
                    error_reason = SEQ_READ_ERROR_UNEXPECTED_EOF;
                    memset(dst_bytes + bytes_read, 0, bytes_needed - bytes_read);
                    read_aborted = true;
                    break;
                }
                bytes_read += (size_t)n;
            }

            uint32_t frames_read = (uint32_t)(bytes_read / bytes_per_frame);
            frames_done += frames_read;
            if (read_aborted) {
                hits_eof = true;
                break;
            }
        }

        atomic_store_explicit(&bank->write_pos, w + frames_done, memory_order_release);
        if (error_reason != SEQ_READ_ERROR_NONE) {
            seq_record_disk_read_error(engine, deck, deck_idx, t, error_reason, error_errno);
        }
        if (hits_eof) {
            atomic_store_explicit(&bank->reached_eof, true, memory_order_release);
        }
    }
}

static bool seq_disk_service_deck(SeqEngine *engine, SeqDeck *deck, int deck_idx) {
    SeqDeckState dstate = (SeqDeckState)atomic_load_explicit(&deck->state, memory_order_acquire);
    if (dstate != SEQ_DECK_ACTIVE && dstate != SEQ_DECK_PRELOADED) {
        return false;
    }

    bool did_work = false;
    uint32_t req_gen = (uint32_t)atomic_load_explicit(&deck->requested_generation, memory_order_acquire);
    uint32_t active_gen = (uint32_t)atomic_load_explicit(&deck->active_generation, memory_order_acquire);

    // Check if there is already a READY or ACTIVE bank matching req_gen.
    bool has_target_gen = false;
    for (int b = 0; b < SEQ_BANK_COUNT; b++) {
        SeqBankState bs = (SeqBankState)atomic_load_explicit(&deck->bank_meta[b].state, memory_order_acquire);
        uint32_t bg = (uint32_t)atomic_load_explicit(&deck->bank_meta[b].generation, memory_order_acquire);
        if ((bs == SEQ_BANK_READY || bs == SEQ_BANK_ACTIVE) && bg == req_gen) {
            has_target_gen = true;
            break;
        }
    }

    // 1) If requested generation is not yet filled in any bank, claim a non-active bank and fill it.
    if (req_gen > 0 && !has_target_gen && req_gen != active_gen) {
        int chosen_bank = -1;
        for (int b = 0; b < SEQ_BANK_COUNT; b++) {
            int expected = SEQ_BANK_FREE;
            if (atomic_compare_exchange_strong_explicit(
                    &deck->bank_meta[b].state,
                    &expected,
                    SEQ_BANK_FILLING,
                    memory_order_acq_rel,
                    memory_order_acquire)) {
                chosen_bank = b;
                break;
            }
        }
        if (chosen_bank < 0) {
            // Reclaim a stale READY bank that hasn't been claimed by the RT thread yet.
            for (int b = 0; b < SEQ_BANK_COUNT; b++) {
                int expected = SEQ_BANK_READY;
                if (atomic_compare_exchange_strong_explicit(
                        &deck->bank_meta[b].state,
                        &expected,
                        SEQ_BANK_FILLING,
                        memory_order_acq_rel,
                        memory_order_acquire)) {
                    chosen_bank = b;
                    break;
                }
            }
        }

        if (chosen_bank >= 0) {
            int64_t target_frame = atomic_load_explicit(&deck->seek_target_frame, memory_order_acquire);
            if (target_frame < deck->trim_start_frame) target_frame = deck->trim_start_frame;
            if (target_frame > deck->trim_end_frame) target_frame = deck->trim_end_frame;

            for (uint32_t t = 0; t < deck->track_count; t++) {
                SeqTrackBank *tb = &deck->tracks[t].banks[chosen_bank];
                atomic_store_explicit(&tb->read_pos, 0, memory_order_relaxed);
                atomic_store_explicit(&tb->write_pos, 0, memory_order_relaxed);
                atomic_store_explicit(&tb->reached_eof, false, memory_order_relaxed);
            }

            atomic_store_explicit(&deck->bank_meta[chosen_bank].start_frame, target_frame, memory_order_relaxed);
            atomic_store_explicit(&deck->bank_meta[chosen_bank].generation, req_gen, memory_order_relaxed);

            // Fill entire ring buffer capacity for maximum initial headroom.
            seq_disk_read_into_bank(engine, deck, deck_idx, chosen_bank, target_frame, engine->ring_buffer_frames);

            atomic_store_explicit(&deck->bank_meta[chosen_bank].state, SEQ_BANK_READY, memory_order_release);
            pthread_cond_broadcast(&engine->prefill_cond);
            did_work = true;
        }
    }

    // 2) Keep ACTIVE bank topped up while streaming.
    for (int b = 0; b < SEQ_BANK_COUNT; b++) {
        SeqBankState bs = (SeqBankState)atomic_load_explicit(&deck->bank_meta[b].state, memory_order_acquire);
        if (bs == SEQ_BANK_ACTIVE) {
            int64_t start_frame = atomic_load_explicit(&deck->bank_meta[b].start_frame, memory_order_acquire);
            // Check if any track has enough free space to justify a disk chunk read.
            bool needs_refill = false;
            uint32_t threshold = engine->ring_buffer_frames / 4u;
            if (threshold < 4096u) threshold = 4096u;
            if (threshold > engine->disk_chunk_frames) threshold = engine->disk_chunk_frames;

            for (uint32_t t = 0; t < deck->track_count; t++) {
                SeqTrackBank *tb = &deck->tracks[t].banks[b];
                if (atomic_load_explicit(&tb->reached_eof, memory_order_relaxed)) {
                    continue;
                }
                uint64_t r = atomic_load_explicit(&tb->read_pos, memory_order_acquire);
                uint64_t w = atomic_load_explicit(&tb->write_pos, memory_order_relaxed);
                uint64_t free_frames = (w >= r && (w - r) <= engine->ring_buffer_frames)
                    ? ((uint64_t)engine->ring_buffer_frames - (w - r))
                    : 0;
                if (free_frames >= threshold) {
                    needs_refill = true;
                    break;
                }
            }

            if (needs_refill) {
                seq_disk_read_into_bank(engine, deck, deck_idx, b, start_frame, engine->disk_chunk_frames);
                did_work = true;
            }
        }
    }

    return did_work;
}

static void *seq_disk_thread_main(void *arg) {
    SeqEngine *engine = (SeqEngine *)arg;

#ifdef __APPLE__
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);
    pthread_setname_np("com.secuencias.audio.diskreader");
#endif

    pthread_mutex_lock(&engine->disk_mutex);
    while (!engine->disk_should_exit) {
        bool did_work = false;
        for (int d = 0; d < SEQ_DECK_COUNT; d++) {
            if (seq_disk_service_deck(engine, &engine->decks[d], d)) {
                did_work = true;
            }
        }

        if (engine->disk_should_exit) {
            break;
        }

        if (did_work) {
            // Check immediately for more pending work (e.g., another seek or low buffer).
            continue;
        }

        SeqTransportState desired = (SeqTransportState)atomic_load_explicit(&engine->desired_transport, memory_order_acquire);
        SeqTransportState actual = (SeqTransportState)atomic_load_explicit(&engine->actual_transport, memory_order_acquire);
        bool active_streaming = (desired == SEQ_TRANSPORT_PLAYING || actual == SEQ_TRANSPORT_PLAYING || actual == SEQ_TRANSPORT_PAUSING || actual == SEQ_TRANSPORT_STOPPING);

        if (active_streaming) {
            // Short 8ms timed wait while playing: keeps ring buffers topped up without RT locks.
            struct timeval tv;
            gettimeofday(&tv, NULL);
            struct timespec ts;
            ts.tv_sec = tv.tv_sec;
            ts.tv_nsec = (tv.tv_usec + 8000L) * 1000L;
            if (ts.tv_nsec >= 1000000000L) {
                ts.tv_sec += 1;
                ts.tv_nsec -= 1000000000L;
            }
            pthread_cond_timedwait(&engine->disk_cond, &engine->disk_mutex, &ts);
        } else {
            // Idle when stopped/paused and prefilled: 0% CPU until woken by control thread.
            pthread_cond_wait(&engine->disk_cond, &engine->disk_mutex);
        }
    }
    pthread_mutex_unlock(&engine->disk_mutex);
    return NULL;
}

static void seq_wake_disk_thread(SeqEngine *engine) {
    pthread_mutex_lock(&engine->disk_mutex);
    pthread_cond_signal(&engine->disk_cond);
    pthread_mutex_unlock(&engine->disk_mutex);
}

// ============================================================================
// Real-Time Audio Render Callback Helpers (100% RT-safe, pure C11)
// ============================================================================

static inline void seq_rt_zero_output(
    const SeqChannelBuffer *output_channels,
    uint32_t output_channel_count,
    uint32_t start_offset,
    uint32_t frame_count
) {
    for (uint32_t c = 0; c < output_channel_count; c++) {
        float *dst = output_channels[c].data;
        uint32_t stride = output_channels[c].stride;
        if (!dst || stride == 0) continue;
        if (stride == 1) {
            memset(dst + start_offset, 0, (size_t)frame_count * sizeof(float));
        } else {
            float *p = dst + ((size_t)start_offset * stride);
            for (uint32_t i = 0; i < frame_count; i++) {
                *p = 0.0f;
                p += stride;
            }
        }
    }
}

static inline void seq_rt_apply_deferred_fade_restore(SeqEngine *engine) {
    if (atomic_exchange_explicit(&engine->restore_musical_fade_when_silent, false, memory_order_acq_rel)) {
        engine->musical_fade_current = 1.0f;
        seq_atomic_store_float(&engine->musical_fade_target_bits, 1.0f);
        seq_atomic_store_float(&engine->musical_fade_current_bits, 1.0f);
    }
}

static inline void seq_rt_snap_deck_tracks(SeqDeck *deck) {
    if (!deck) return;
    for (uint32_t t = 0; t < deck->track_count; t++) {
        SeqTrackSlot *track = &deck->tracks[t];
        track->current_gain = seq_atomic_load_float(&track->target_gain_bits);
        track->active_packed_route = (uint32_t)atomic_load_explicit(&track->packed_route, memory_order_acquire);
        track->active_is_cue_signal = atomic_load_explicit(&track->is_cue_signal, memory_order_acquire);
    }
}

static inline void seq_rt_snap_gains(SeqEngine *engine, SeqDeck *deck) {
    seq_rt_snap_deck_tracks(deck);
    engine->master_current_gain = seq_atomic_load_float(&engine->master_target_gain_bits);
}

static inline bool seq_rt_try_claim_ready_bank(SeqDeck *deck, uint32_t min_generation) {
    int old_bank = atomic_load_explicit(&deck->active_bank, memory_order_relaxed);
    for (int b = 0; b < SEQ_BANK_COUNT; b++) {
        SeqBankState bs = (SeqBankState)atomic_load_explicit(&deck->bank_meta[b].state, memory_order_acquire);
        if (bs != SEQ_BANK_READY) continue;
        uint32_t bg = (uint32_t)atomic_load_explicit(&deck->bank_meta[b].generation, memory_order_acquire);
        if (bg < min_generation) continue;

        int expected = SEQ_BANK_READY;
        if (atomic_compare_exchange_strong_explicit(
                &deck->bank_meta[b].state,
                &expected,
                SEQ_BANK_ACTIVE,
                memory_order_acq_rel,
                memory_order_acquire)) {
            if (old_bank >= 0 && old_bank < SEQ_BANK_COUNT && old_bank != b) {
                atomic_store_explicit(&deck->bank_meta[old_bank].state, SEQ_BANK_FREE, memory_order_release);
            }
            int64_t start_frame = atomic_load_explicit(&deck->bank_meta[b].start_frame, memory_order_acquire);
            atomic_store_explicit(&deck->active_bank, b, memory_order_release);
            atomic_store_explicit(&deck->active_generation, bg, memory_order_release);
            atomic_store_explicit(&deck->current_frame, start_frame, memory_order_release);
            return true;
        }
    }
    return false;
}

static inline bool seq_rt_try_auto_advance(SeqEngine *engine, int old_deck_idx) {
    int next_idx = atomic_load_explicit(&engine->preloaded_deck_index, memory_order_seq_cst);
    if (next_idx < 0 || next_idx >= SEQ_DECK_COUNT || next_idx == old_deck_idx) {
        return false;
    }

    SeqDeck *next_deck = &engine->decks[next_idx];
    int expected_state = SEQ_DECK_PRELOADED;
    if (!atomic_compare_exchange_strong_explicit(
            &next_deck->state,
            &expected_state,
            SEQ_DECK_ACTIVE,
            memory_order_seq_cst,
            memory_order_seq_cst)) {
        return false;
    }

    if (!seq_rt_try_claim_ready_bank(next_deck, 1u)) {
        atomic_store_explicit(&next_deck->state, SEQ_DECK_PRELOADED, memory_order_seq_cst);
        return false;
    }

    atomic_store_explicit(&engine->active_deck_index, next_idx, memory_order_seq_cst);
    int expected_preload = next_idx;
    (void)atomic_compare_exchange_strong_explicit(
        &engine->preloaded_deck_index,
        &expected_preload,
        -1,
        memory_order_seq_cst,
        memory_order_seq_cst
    );
    atomic_store_explicit(&engine->decks[old_deck_idx].state, SEQ_DECK_RETIRING, memory_order_seq_cst);

    // Reset musical fade to unity for the incoming next song and snap its own per-track routes & gains.
    atomic_store_explicit(&engine->restore_musical_fade_when_silent, false, memory_order_release);
    engine->musical_fade_current = 1.0f;
    seq_atomic_store_float(&engine->musical_fade_target_bits, 1.0f);
    seq_atomic_store_float(&engine->musical_fade_current_bits, 1.0f);
    seq_rt_snap_deck_tracks(next_deck);
    engine->transport_gain = 0.0f; // smooth 5ms ramp-in on incoming song

    atomic_fetch_add_explicit(&engine->auto_advanced_count, 1u, memory_order_release);
    return true;
}

static inline void seq_rt_render_test_tone(
    SeqEngine *engine,
    const SeqChannelBuffer *output_channels,
    uint32_t output_channel_count,
    uint32_t start_offset,
    uint32_t frame_count,
    uint64_t *io_touched_mask
) {
    bool enabled = atomic_load_explicit(&engine->test_tone_enabled, memory_order_acquire);
    if (!enabled && engine->test_tone_gain <= 0.0f) {
        return;
    }

    uint32_t channel = (uint32_t)atomic_load_explicit(&engine->test_tone_channel, memory_order_relaxed);
    float freq = seq_atomic_load_float(&engine->test_tone_freq_bits);
    float target_amp = enabled ? seq_atomic_load_float(&engine->test_tone_amp_bits) : 0.0f;
    target_amp = seq_clampf(target_amp, 0.0f, 0.25f);

    uint64_t remaining = atomic_load_explicit(&engine->test_tone_remaining_frames, memory_order_relaxed);
    bool has_duration = (remaining > 0);
    if (has_duration && enabled) {
        if (remaining <= (uint64_t)frame_count) {
            atomic_store_explicit(&engine->test_tone_remaining_frames, 0, memory_order_relaxed);
            atomic_store_explicit(&engine->test_tone_enabled, false, memory_order_release);
            target_amp = 0.0f;
        } else {
            atomic_store_explicit(&engine->test_tone_remaining_frames, remaining - frame_count, memory_order_relaxed);
        }
    }

    float ramp_step = (engine->ramp_frames > 0) ? (1.0f / (float)engine->ramp_frames) : 1.0f;
    double phase_inc = (SEQ_TWO_PI * (double)freq) / (double)SEQ_SAMPLE_RATE;
    double phase = engine->test_tone_phase;
    float gain = engine->test_tone_gain;

    bool valid_channel = (channel < output_channel_count && output_channels[channel].data != NULL && output_channels[channel].stride > 0);
    if (valid_channel && io_touched_mask) {
        *io_touched_mask |= (1ULL << channel);
    }
    float *dst = valid_channel ? (output_channels[channel].data + ((size_t)start_offset * output_channels[channel].stride)) : NULL;
    uint32_t stride = valid_channel ? output_channels[channel].stride : 0;

    for (uint32_t i = 0; i < frame_count; i++) {
        gain = seq_slew(gain, target_amp, ramp_step);
        float sample = (float)sin(phase) * gain;
        phase += phase_inc;
        if (phase >= SEQ_TWO_PI) {
            phase -= SEQ_TWO_PI;
        }
        if (dst) {
            *dst = sample;
            dst += stride;
        }
    }

    engine->test_tone_phase = phase;
    engine->test_tone_gain = gain;
}

static inline uint32_t seq_rt_mix_track_segment(
    const float *src,
    uint32_t track_ch,
    uint64_t read_pos,
    uint32_t ring_mask,
    uint32_t packed_route,
    bool is_cue,
    const float *transport_env,
    const float *musical_env,
    const SeqChannelBuffer *output_channels,
    uint32_t output_channel_count,
    uint32_t out_offset,
    uint32_t start_i,
    uint32_t end_i,
    float *io_g,
    float target_g,
    float ramp_step,
    bool stop_at_zero,
    bool meter_enabled,
    float *io_track_peak,
    uint64_t *io_touched_mask
) {
    SeqRouteMode mode = SEQ_ROUTE_UNASSIGNED;
    uint8_t left_ch = 255;
    uint8_t right_ch = 255;
    seq_unpack_route(packed_route, &mode, &left_ch, &right_ch);

    float g = *io_g;
    float pk = *io_track_peak;
    uint32_t i = start_i;

    if (mode == SEQ_ROUTE_MONO) {
        bool valid = (left_ch < output_channel_count && output_channels[left_ch].data != NULL && output_channels[left_ch].stride > 0);
        if (valid) {
            *io_touched_mask |= (1ULL << left_ch);
            uint32_t stride = output_channels[left_ch].stride;
            float *dst = output_channels[left_ch].data + ((size_t)(out_offset + start_i) * stride);
            if (track_ch == 2u) {
                if (meter_enabled) {
                    for (; i < end_i; i++) {
                        g = seq_slew(g, target_g, ramp_step);
                        float eff = g * transport_env[i] * (is_cue ? 1.0f : musical_env[i]);
                        uint32_t idx = (uint32_t)((read_pos + i) & (uint64_t)ring_mask);
                        float sL = src[(size_t)idx * 2u] * eff;
                        float sR = src[(size_t)idx * 2u + 1u] * eff;
                        float aL = fabsf(sL);
                        float aR = fabsf(sR);
                        if (aL > pk) pk = aL;
                        if (aR > pk) pk = aR;
                        *dst += (sL + sR) * 0.5f;
                        dst += stride;
                        if (stop_at_zero && g <= 0.0f) { i++; break; }
                    }
                } else {
                    for (; i < end_i; i++) {
                        g = seq_slew(g, target_g, ramp_step);
                        float eff = g * transport_env[i] * (is_cue ? 1.0f : musical_env[i]);
                        uint32_t idx = (uint32_t)((read_pos + i) & (uint64_t)ring_mask);
                        *dst += (src[(size_t)idx * 2u] + src[(size_t)idx * 2u + 1u]) * 0.5f * eff;
                        dst += stride;
                        if (stop_at_zero && g <= 0.0f) { i++; break; }
                    }
                }
            } else {
                if (meter_enabled) {
                    for (; i < end_i; i++) {
                        g = seq_slew(g, target_g, ramp_step);
                        float eff = g * transport_env[i] * (is_cue ? 1.0f : musical_env[i]);
                        uint32_t idx = (uint32_t)((read_pos + i) & (uint64_t)ring_mask);
                        float s = src[idx] * eff;
                        float a = fabsf(s);
                        if (a > pk) pk = a;
                        *dst += s;
                        dst += stride;
                        if (stop_at_zero && g <= 0.0f) { i++; break; }
                    }
                } else {
                    for (; i < end_i; i++) {
                        g = seq_slew(g, target_g, ramp_step);
                        float eff = g * transport_env[i] * (is_cue ? 1.0f : musical_env[i]);
                        uint32_t idx = (uint32_t)((read_pos + i) & (uint64_t)ring_mask);
                        *dst += src[idx] * eff;
                        dst += stride;
                        if (stop_at_zero && g <= 0.0f) { i++; break; }
                    }
                }
            }
        } else {
            // Invalid output channel: remain strictly silent (never reroute to another channel).
            if (meter_enabled) {
                for (; i < end_i; i++) {
                    g = seq_slew(g, target_g, ramp_step);
                    float eff = g * transport_env[i] * (is_cue ? 1.0f : musical_env[i]);
                    uint32_t idx = (uint32_t)((read_pos + i) & (uint64_t)ring_mask);
                    if (track_ch == 2u) {
                        float aL = fabsf(src[(size_t)idx * 2u] * eff);
                        float aR = fabsf(src[(size_t)idx * 2u + 1u] * eff);
                        if (aL > pk) pk = aL;
                        if (aR > pk) pk = aR;
                    } else {
                        float a = fabsf(src[idx] * eff);
                        if (a > pk) pk = a;
                    }
                    if (stop_at_zero && g <= 0.0f) { i++; break; }
                }
            } else {
                for (; i < end_i; i++) {
                    g = seq_slew(g, target_g, ramp_step);
                    if (stop_at_zero && g <= 0.0f) { i++; break; }
                }
            }
        }
    } else if (mode == SEQ_ROUTE_STEREO) {
        bool valid_l = (left_ch < output_channel_count && output_channels[left_ch].data != NULL && output_channels[left_ch].stride > 0);
        bool valid_r = (right_ch < output_channel_count && output_channels[right_ch].data != NULL && output_channels[right_ch].stride > 0);
        if (valid_l && valid_r) {
            *io_touched_mask |= (1ULL << left_ch) | (1ULL << right_ch);
            uint32_t stride_l = output_channels[left_ch].stride;
            uint32_t stride_r = output_channels[right_ch].stride;
            float *dst_l = output_channels[left_ch].data + ((size_t)(out_offset + start_i) * stride_l);
            float *dst_r = output_channels[right_ch].data + ((size_t)(out_offset + start_i) * stride_r);
            if (track_ch == 2u) {
                if (meter_enabled) {
                    for (; i < end_i; i++) {
                        g = seq_slew(g, target_g, ramp_step);
                        float eff = g * transport_env[i] * (is_cue ? 1.0f : musical_env[i]);
                        uint32_t idx = (uint32_t)((read_pos + i) & (uint64_t)ring_mask);
                        float sL = src[(size_t)idx * 2u] * eff;
                        float sR = src[(size_t)idx * 2u + 1u] * eff;
                        float aL = fabsf(sL);
                        float aR = fabsf(sR);
                        if (aL > pk) pk = aL;
                        if (aR > pk) pk = aR;
                        *dst_l += sL;
                        *dst_r += sR;
                        dst_l += stride_l;
                        dst_r += stride_r;
                        if (stop_at_zero && g <= 0.0f) { i++; break; }
                    }
                } else {
                    for (; i < end_i; i++) {
                        g = seq_slew(g, target_g, ramp_step);
                        float eff = g * transport_env[i] * (is_cue ? 1.0f : musical_env[i]);
                        uint32_t idx = (uint32_t)((read_pos + i) & (uint64_t)ring_mask);
                        *dst_l += src[(size_t)idx * 2u] * eff;
                        *dst_r += src[(size_t)idx * 2u + 1u] * eff;
                        dst_l += stride_l;
                        dst_r += stride_r;
                        if (stop_at_zero && g <= 0.0f) { i++; break; }
                    }
                }
            } else {
                // Mono track to stereo pair: send identical signal to both L and R.
                if (meter_enabled) {
                    for (; i < end_i; i++) {
                        g = seq_slew(g, target_g, ramp_step);
                        float eff = g * transport_env[i] * (is_cue ? 1.0f : musical_env[i]);
                        uint32_t idx = (uint32_t)((read_pos + i) & (uint64_t)ring_mask);
                        float s = src[idx] * eff;
                        float a = fabsf(s);
                        if (a > pk) pk = a;
                        *dst_l += s;
                        *dst_r += s;
                        dst_l += stride_l;
                        dst_r += stride_r;
                        if (stop_at_zero && g <= 0.0f) { i++; break; }
                    }
                } else {
                    for (; i < end_i; i++) {
                        g = seq_slew(g, target_g, ramp_step);
                        float eff = g * transport_env[i] * (is_cue ? 1.0f : musical_env[i]);
                        uint32_t idx = (uint32_t)((read_pos + i) & (uint64_t)ring_mask);
                        float s = src[idx] * eff;
                        *dst_l += s;
                        *dst_r += s;
                        dst_l += stride_l;
                        dst_r += stride_r;
                        if (stop_at_zero && g <= 0.0f) { i++; break; }
                    }
                }
            }
        } else {
            // Stereo route with missing channel(s): remain strictly silent (never reroute or half-route).
            if (meter_enabled) {
                for (; i < end_i; i++) {
                    g = seq_slew(g, target_g, ramp_step);
                    float eff = g * transport_env[i] * (is_cue ? 1.0f : musical_env[i]);
                    uint32_t idx = (uint32_t)((read_pos + i) & (uint64_t)ring_mask);
                    if (track_ch == 2u) {
                        float aL = fabsf(src[(size_t)idx * 2u] * eff);
                        float aR = fabsf(src[(size_t)idx * 2u + 1u] * eff);
                        if (aL > pk) pk = aL;
                        if (aR > pk) pk = aR;
                    } else {
                        float a = fabsf(src[idx] * eff);
                        if (a > pk) pk = a;
                    }
                    if (stop_at_zero && g <= 0.0f) { i++; break; }
                }
            } else {
                for (; i < end_i; i++) {
                    g = seq_slew(g, target_g, ramp_step);
                    if (stop_at_zero && g <= 0.0f) { i++; break; }
                }
            }
        }
    } else {
        // Unassigned ("Sin salida"): no output written; post-fader meter still tracks signal if enabled.
        if (meter_enabled) {
            for (; i < end_i; i++) {
                g = seq_slew(g, target_g, ramp_step);
                float eff = g * transport_env[i] * (is_cue ? 1.0f : musical_env[i]);
                uint32_t idx = (uint32_t)((read_pos + i) & (uint64_t)ring_mask);
                if (track_ch == 2u) {
                    float aL = fabsf(src[(size_t)idx * 2u] * eff);
                    float aR = fabsf(src[(size_t)idx * 2u + 1u] * eff);
                    if (aL > pk) pk = aL;
                    if (aR > pk) pk = aR;
                } else {
                    float a = fabsf(src[idx] * eff);
                    if (a > pk) pk = a;
                }
                if (stop_at_zero && g <= 0.0f) { i++; break; }
            }
        } else {
            for (; i < end_i; i++) {
                g = seq_slew(g, target_g, ramp_step);
                if (stop_at_zero && g <= 0.0f) { i++; break; }
            }
        }
    }

    *io_g = g;
    *io_track_peak = pk;
    return i;
}

static inline void seq_rt_mix_slice(
    SeqEngine *engine,
    SeqDeck *deck,
    int bank_idx,
    const SeqChannelBuffer *output_channels,
    uint32_t output_channel_count,
    uint32_t out_offset,
    uint32_t slice_frames,
    bool transport_ramping_down,
    bool *out_had_underrun,
    uint32_t *out_underrun_frames,
    uint64_t *io_touched_mask
) {
    if (slice_frames == 0) return;

    const uint32_t mask = engine->ring_buffer_mask;
    const uint32_t track_count = deck->track_count;
    const float ramp_step = (engine->ramp_frames > 0) ? (1.0f / (float)engine->ramp_frames) : 1.0f;
    const bool meter_enabled = atomic_load_explicit(&engine->metering_enabled, memory_order_relaxed);

    // Step 1: Verify aligned availability across all tracks (zero inter-track skew guarantee!).
    uint32_t aligned_frames = slice_frames;
    uint32_t local_min_fill = engine->ring_buffer_frames;
    bool track_underrun = false;

    for (uint32_t t = 0; t < track_count; t++) {
        SeqTrackBank *tb = &deck->tracks[t].banks[bank_idx];
        uint64_t r = atomic_load_explicit(&tb->read_pos, memory_order_relaxed);
        uint64_t w = atomic_load_explicit(&tb->write_pos, memory_order_acquire);
        bool eof = atomic_load_explicit(&tb->reached_eof, memory_order_acquire);
        uint64_t avail = (w >= r) ? (w - r) : 0;

        if (!eof && avail < (uint64_t)local_min_fill) {
            local_min_fill = (uint32_t)avail;
        }

        if (avail < (uint64_t)aligned_frames && !eof) {
            aligned_frames = (uint32_t)avail;
            track_underrun = true;
        }
    }

    // Update minimum observed buffer fill metric atomically (lock-free CAS).
    if (track_count > 0 && local_min_fill < engine->ring_buffer_frames) {
        uint_fast32_t prev_min = atomic_load_explicit(&engine->min_buffer_fill_frames, memory_order_relaxed);
        while (local_min_fill < (uint32_t)prev_min) {
            if (atomic_compare_exchange_weak_explicit(
                    &engine->min_buffer_fill_frames,
                    &prev_min,
                    (uint_fast32_t)local_min_fill,
                    memory_order_relaxed,
                    memory_order_relaxed)) {
                break;
            }
        }
    }

    if (track_underrun) {
        *out_had_underrun = true;
        *out_underrun_frames += (slice_frames - aligned_frames);
    }

    if (aligned_frames == 0) {
        return;
    }

    // Step 2: Precompute per-sample transport, musical fade, and master envelopes on stack (<= 256 floats each).
    float transport_env[SEQ_RENDER_SUBBLOCK_FRAMES];
    float musical_env[SEQ_RENDER_SUBBLOCK_FRAMES];
    float master_env[SEQ_RENDER_SUBBLOCK_FRAMES];

    int64_t cur_frame = atomic_load_explicit(&deck->current_frame, memory_order_relaxed);
    int64_t trim_end = deck->trim_end_frame;
    float t_gain = engine->transport_gain;
    float t_target = transport_ramping_down ? 0.0f : 1.0f;

    float m_gain = engine->musical_fade_current;
    float m_target = seq_atomic_load_float(&engine->musical_fade_target_bits);
    float m_step = seq_atomic_load_float(&engine->musical_fade_step_bits);
    if (m_step <= 0.0f) {
        m_step = ramp_step;
    }

    float master_g = engine->master_current_gain;
    float master_target = seq_atomic_load_float(&engine->master_target_gain_bits);
    bool master_needs_apply = false;

    for (uint32_t i = 0; i < aligned_frames; i++) {
        t_gain = seq_slew(t_gain, t_target, ramp_step);
        m_gain = seq_slew(m_gain, m_target, m_step);
        master_g = seq_slew(master_g, master_target, ramp_step);

        // Short fade-out envelope at trim_end_frame to prevent end-of-song clicks.
        float end_env = 1.0f;
        int64_t remaining_song = trim_end - (cur_frame + (int64_t)i);
        if (engine->ramp_frames > 0 && remaining_song <= (int64_t)engine->ramp_frames) {
            int64_t rem = remaining_song - 1;
            if (rem < 0) rem = 0;
            end_env = (float)rem / (float)engine->ramp_frames;
        }

        transport_env[i] = t_gain * end_env;
        musical_env[i] = m_gain;
        master_env[i] = master_g;
        if (master_g != 1.0f) {
            master_needs_apply = true;
        }
    }

    engine->transport_gain = t_gain;
    engine->musical_fade_current = m_gain;
    engine->master_current_gain = master_g;
    seq_atomic_store_float(&engine->musical_fade_current_bits, m_gain);

    // Step 3: Route every track directly from its ring buffer to its assigned output channel(s)
    // with anti-click ramp down -> switch -> ramp up on route change. Zero intermediate buses!
    uint64_t touched_channel_mask = 0;

    for (uint32_t t = 0; t < track_count; t++) {
        SeqTrackSlot *track = &deck->tracks[t];
        SeqTrackBank *tb = &track->banks[bank_idx];
        uint64_t r = atomic_load_explicit(&tb->read_pos, memory_order_relaxed);
        uint64_t w = atomic_load_explicit(&tb->write_pos, memory_order_acquire);
        uint64_t avail = (w >= r) ? (w - r) : 0;
        uint32_t readable = (avail < (uint64_t)aligned_frames) ? (uint32_t)avail : aligned_frames;

        uint32_t desired_packed = (uint32_t)atomic_load_explicit(&track->packed_route, memory_order_acquire);
        bool desired_cue = atomic_load_explicit(&track->is_cue_signal, memory_order_acquire);
        uint32_t active_packed = track->active_packed_route;
        bool active_cue = track->active_is_cue_signal;

        float target_g = seq_atomic_load_float(&track->target_gain_bits);
        float g = track->current_gain;

        bool cue_needs_ramp = (desired_cue != active_cue) && (m_gain < 0.999f || m_target < 0.999f);
        if (desired_cue != active_cue && !cue_needs_ramp) {
            active_cue = desired_cue;
            track->active_is_cue_signal = active_cue;
        }

        bool route_change_pending = (desired_packed != active_packed) || cue_needs_ramp;
        if (route_change_pending) {
            SeqRouteMode active_mode = SEQ_ROUTE_UNASSIGNED;
            uint8_t dummy_l = 255;
            uint8_t dummy_r = 255;
            seq_unpack_route(active_packed, &active_mode, &dummy_l, &dummy_r);
            if (g <= 0.0f || active_mode == SEQ_ROUTE_UNASSIGNED) {
                if (active_mode == SEQ_ROUTE_UNASSIGNED && desired_packed != active_packed) {
                    g = 0.0f;
                }
                active_packed = desired_packed;
                active_cue = desired_cue;
                track->active_packed_route = active_packed;
                track->active_is_cue_signal = active_cue;
                route_change_pending = false;
            }
        }

        const float *src = tb->buffer;
        const uint32_t ch = track->channel_count;
        float track_peak = 0.0f;

        if (src != NULL && readable > 0) {
            uint32_t pos = 0;
            if (route_change_pending) {
                pos = seq_rt_mix_track_segment(
                    src, ch, r, mask,
                    active_packed, active_cue,
                    transport_env, musical_env,
                    output_channels, output_channel_count, out_offset,
                    0, readable,
                    &g, 0.0f, ramp_step, true,
                    meter_enabled, &track_peak, &touched_channel_mask
                );
                if (g <= 0.0f) {
                    active_packed = desired_packed;
                    active_cue = desired_cue;
                    track->active_packed_route = active_packed;
                    track->active_is_cue_signal = active_cue;
                    route_change_pending = false;
                }
            }
            if (!route_change_pending && pos < readable) {
                (void)seq_rt_mix_track_segment(
                    src, ch, r, mask,
                    active_packed, active_cue,
                    transport_env, musical_env,
                    output_channels, output_channel_count, out_offset,
                    pos, readable,
                    &g, target_g, ramp_step, false,
                    meter_enabled, &track_peak, &touched_channel_mask
                );
            }
            for (uint32_t i = readable; i < aligned_frames; i++) {
                if (route_change_pending) {
                    g = seq_slew(g, 0.0f, ramp_step);
                    if (g <= 0.0f) {
                        active_packed = desired_packed;
                        active_cue = desired_cue;
                        track->active_packed_route = active_packed;
                        track->active_is_cue_signal = active_cue;
                        route_change_pending = false;
                    }
                } else {
                    g = seq_slew(g, target_g, ramp_step);
                }
            }
        } else {
            for (uint32_t i = 0; i < aligned_frames; i++) {
                if (route_change_pending) {
                    g = seq_slew(g, 0.0f, ramp_step);
                    if (g <= 0.0f) {
                        active_packed = desired_packed;
                        active_cue = desired_cue;
                        track->active_packed_route = active_packed;
                        track->active_is_cue_signal = active_cue;
                        route_change_pending = false;
                    }
                } else {
                    g = seq_slew(g, target_g, ramp_step);
                }
            }
        }

        if (meter_enabled) {
            if (track_peak > seq_atomic_load_float(&track->peak_bits)) {
                seq_atomic_store_float(&track->peak_bits, track_peak);
            }
            if (track_peak >= 1.0f) {
                atomic_store_explicit(&track->clip_latched, true, memory_order_relaxed);
            }
        }

        track->current_gain = g;
        atomic_store_explicit(&tb->read_pos, r + readable, memory_order_release);
    }

    // Step 4: Apply master fader to all touched output channels and publish master post-fader peak.
    if ((master_needs_apply || meter_enabled) && touched_channel_mask != 0) {
        float master_peak = 0.0f;
        uint64_t ch_bits = touched_channel_mask;
        while (ch_bits != 0) {
            uint32_t c = (uint32_t)__builtin_ctzll(ch_bits);
            ch_bits &= (ch_bits - 1ULL);
            if (c >= output_channel_count) break;
            float *dst = output_channels[c].data;
            uint32_t stride = output_channels[c].stride;
            if (!dst || stride == 0) continue;
            float *p = dst + ((size_t)out_offset * stride);
            if (master_needs_apply && meter_enabled) {
                for (uint32_t i = 0; i < aligned_frames; i++) {
                    float v = (*p) * master_env[i];
                    *p = v;
                    float a = fabsf(v);
                    if (a > master_peak) master_peak = a;
                    p += stride;
                }
            } else if (master_needs_apply) {
                for (uint32_t i = 0; i < aligned_frames; i++) {
                    *p *= master_env[i];
                    p += stride;
                }
            } else {
                for (uint32_t i = 0; i < aligned_frames; i++) {
                    float a = fabsf(*p);
                    if (a > master_peak) master_peak = a;
                    p += stride;
                }
            }
        }
        if (meter_enabled) {
            if (master_peak > seq_atomic_load_float(&engine->master_peak_bits)) {
                seq_atomic_store_float(&engine->master_peak_bits, master_peak);
            }
            if (master_peak >= 1.0f) {
                atomic_store_explicit(&engine->master_clip_latched, true, memory_order_relaxed);
            }
        }
    }

    if (io_touched_mask) {
        *io_touched_mask |= touched_channel_mask;
    }

    // Step 5: Advance single shared sample clock for all tracks simultaneously.
    atomic_store_explicit(&deck->current_frame, cur_frame + (int64_t)aligned_frames, memory_order_release);
}

// ============================================================================
// Single Post-Mix Polyphase Kaiser-Windowed Sinc Sample Rate Converter (Pure C)
// ============================================================================

static uint64_t seq_gcd_u64(uint64_t a, uint64_t b) {
    while (b != 0) {
        uint64_t t = a % b;
        a = b;
        b = t;
    }
    return a > 0 ? a : 1;
}

static double seq_bessel_i0(double x) {
    double sum = 1.0;
    double term = 1.0;
    double half_x = 0.5 * x;
    for (int k = 1; k <= 40; k++) {
        term *= (half_x / (double)k);
        double term_sq = term * term;
        sum += term_sq;
        if (term_sq < sum * 1e-16) {
            break;
        }
    }
    return sum;
}

static void seq_resampler_reset_state(SeqResampler *rs) {
    if (!rs) return;
    if (rs->history) {
        memset(rs->history, 0, (size_t)SEQ_MAX_OUTPUT_CHANNELS * (size_t)SEQ_RESAMPLER_HIST_STRIDE * sizeof(float));
    }
    rs->read_idx = 0;
    rs->write_idx = SEQ_RESAMPLER_HALF - 1u;
    rs->frac_num = 0;
    rs->drain_zeros_remaining = 0;
    memset(rs->non_zero_countdown, 0, sizeof(rs->non_zero_countdown));
}

static void seq_resampler_build_coeffs(SeqResampler *rs, uint32_t output_rate_hz) {
    rs->output_sample_rate = output_rate_hz;
    if (output_rate_hz == (uint32_t)SEQ_SAMPLE_RATE || !rs->coeffs || !rs->history) {
        rs->active = false;
        rs->ratio_p = 1;
        rs->ratio_q = 1;
        rs->num_phases = 1;
        rs->use_exact_phases = true;
        seq_resampler_reset_state(rs);
        return;
    }

    uint64_t g = seq_gcd_u64((uint64_t)SEQ_SAMPLE_RATE, (uint64_t)output_rate_hz);
    rs->ratio_p = (uint64_t)SEQ_SAMPLE_RATE / g;
    rs->ratio_q = (uint64_t)output_rate_hz / g;
    rs->use_exact_phases = (rs->ratio_q <= (uint64_t)SEQ_RESAMPLER_MAX_PHASES);
    uint32_t num_phases = rs->use_exact_phases ? (uint32_t)rs->ratio_q : SEQ_RESAMPLER_MAX_PHASES;
    rs->num_phases = num_phases;

    // Anti-aliasing low-pass cutoff (cycles per 48 kHz input sample).
    // For 128-tap Kaiser (beta=10.0), half transition width is ~0.0252 (~1210 Hz),
    // giving ~100 dB stopband attenuation starting right below output Nyquist (22.05 kHz at 44.1 kHz).
    double fc;
    if (output_rate_hz < (uint32_t)SEQ_SAMPLE_RATE) {
        double f_nyq = 0.5 * ((double)output_rate_hz / (double)SEQ_SAMPLE_RATE);
        fc = f_nyq - 0.0265;
        if (fc < f_nyq * 0.5) {
            fc = f_nyq * 0.5;
        }
    } else {
        fc = 0.5 - 0.0265;
    }

    double inv_i0_beta = 1.0 / seq_bessel_i0(SEQ_RESAMPLER_KAISER_BETA);
    uint32_t phases_to_build = rs->use_exact_phases ? num_phases : (num_phases + 1u);
    double tmp[SEQ_RESAMPLER_TAPS];

    for (uint32_t p = 0; p < phases_to_build; p++) {
        double mu = (double)p / (double)num_phases;
        double sum = 0.0;
        for (uint32_t k = 0; k < SEQ_RESAMPLER_TAPS; k++) {
            double tau = (double)k - (double)(SEQ_RESAMPLER_HALF - 1u) - mu;
            double u = tau / (double)SEQ_RESAMPLER_HALF;
            double w;
            if (fabs(u) >= 1.0) {
                w = 0.0;
            } else {
                w = seq_bessel_i0(SEQ_RESAMPLER_KAISER_BETA * sqrt(1.0 - u * u)) * inv_i0_beta;
            }
            double x = 2.0 * fc * tau;
            double s = (fabs(x) < 1e-12) ? 1.0 : (sin(M_PI * x) / (M_PI * x));
            double val = 2.0 * fc * s * w;
            tmp[k] = val;
            sum += val;
        }
        double inv_sum = (fabs(sum) > 1e-12) ? (1.0 / sum) : 1.0;
        float *dst = rs->coeffs + ((size_t)p * (size_t)SEQ_RESAMPLER_TAPS);
        for (uint32_t k = 0; k < SEQ_RESAMPLER_TAPS; k++) {
            dst[k] = (float)(tmp[k] * inv_sum);
        }
    }

    rs->active = true;
    seq_resampler_reset_state(rs);
}

static inline float seq_resampler_dot128(const float * restrict x, const float * restrict h) {
#if SEQ_HAS_NEON
    float32x4_t acc0 = vdupq_n_f32(0.0f);
    float32x4_t acc1 = vdupq_n_f32(0.0f);
    float32x4_t acc2 = vdupq_n_f32(0.0f);
    float32x4_t acc3 = vdupq_n_f32(0.0f);
    for (uint32_t k = 0; k < SEQ_RESAMPLER_TAPS; k += 16u) {
        acc0 = vfmaq_f32(acc0, vld1q_f32(x + k),       vld1q_f32(h + k));
        acc1 = vfmaq_f32(acc1, vld1q_f32(x + k + 4u),  vld1q_f32(h + k + 4u));
        acc2 = vfmaq_f32(acc2, vld1q_f32(x + k + 8u),  vld1q_f32(h + k + 8u));
        acc3 = vfmaq_f32(acc3, vld1q_f32(x + k + 12u), vld1q_f32(h + k + 12u));
    }
    float32x4_t sum = vaddq_f32(vaddq_f32(acc0, acc1), vaddq_f32(acc2, acc3));
    return vaddvq_f32(sum);
#else
    float s0 = 0.0f, s1 = 0.0f, s2 = 0.0f, s3 = 0.0f;
    for (uint32_t k = 0; k < SEQ_RESAMPLER_TAPS; k += 4u) {
        s0 += x[k]      * h[k];
        s1 += x[k + 1u] * h[k + 1u];
        s2 += x[k + 2u] * h[k + 2u];
        s3 += x[k + 3u] * h[k + 3u];
    }
    return (s0 + s1) + (s2 + s3);
#endif
}

static inline float seq_resampler_dot128_interp(
    const float * restrict x,
    const float * restrict h0,
    const float * restrict h1,
    float alpha
) {
    float v0 = seq_resampler_dot128(x, h0);
    float v1 = seq_resampler_dot128(x, h1);
    return v0 + (v1 - v0) * alpha;
}

// ============================================================================
// Core 48 kHz Real-Time Mixer (called directly at 48 kHz or by the resampler)
// ============================================================================

static uint32_t seq_rt_render_48k(
    SeqEngine *engine,
    const SeqChannelBuffer *output_channels,
    uint32_t output_channel_count,
    uint32_t frame_count,
    bool stop_at_silent_boundary,
    bool *io_had_underrun,
    uint32_t *io_underrun_frames,
    uint64_t *io_touched_mask,
    bool *out_boundary_hit
) {
    if (out_boundary_hit) {
        *out_boundary_hit = false;
    }

    // Always start with clean silence on every discrete output channel.
    seq_rt_zero_output(output_channels, output_channel_count, 0, frame_count);

    uint32_t rendered = 0;
    while (rendered < frame_count) {
        uint32_t remaining = frame_count - rendered;
        uint32_t chunk = (remaining < SEQ_RENDER_SUBBLOCK_FRAMES) ? remaining : SEQ_RENDER_SUBBLOCK_FRAMES;

        // seq_cst reads pair with seq_cst deck state transitions on control thread.
        int active_idx = atomic_load_explicit(&engine->active_deck_index, memory_order_seq_cst);
        SeqDeck *deck = (active_idx >= 0 && active_idx < SEQ_DECK_COUNT) ? &engine->decks[active_idx] : NULL;
        if (deck) {
            SeqDeckState ds = (SeqDeckState)atomic_load_explicit(&deck->state, memory_order_seq_cst);
            if (ds != SEQ_DECK_ACTIVE && ds != SEQ_DECK_PRELOADED) {
                deck = NULL;
            }
        }

        SeqTransportState desired = (SeqTransportState)atomic_load_explicit(&engine->desired_transport, memory_order_acquire);
        SeqTransportState actual = (SeqTransportState)atomic_load_explicit(&engine->actual_transport, memory_order_relaxed);

        // Stopped or paused state
        if (actual == SEQ_TRANSPORT_STOPPED || actual == SEQ_TRANSPORT_PAUSED) {
            if (engine->transport_gain <= 0.0f) {
                seq_rt_apply_deferred_fade_restore(engine);
            }

            if (deck) {
                uint32_t req_gen = (uint32_t)atomic_load_explicit(&deck->requested_generation, memory_order_acquire);
                uint32_t act_gen = (uint32_t)atomic_load_explicit(&deck->active_generation, memory_order_relaxed);
                if (req_gen > act_gen) {
                    (void)seq_rt_try_claim_ready_bank(deck, req_gen);
                }
            }

            if (desired == SEQ_TRANSPORT_PLAYING && deck != NULL) {
                // Disable test tone immediately when playback starts.
                atomic_store_explicit(&engine->test_tone_enabled, false, memory_order_release);
                engine->test_tone_gain = 0.0f;

                int bank_idx = atomic_load_explicit(&deck->active_bank, memory_order_relaxed);
                if (bank_idx < 0) {
                    if (seq_rt_try_claim_ready_bank(deck, 1u)) {
                        bank_idx = atomic_load_explicit(&deck->active_bank, memory_order_relaxed);
                    }
                }

                if (bank_idx >= 0) {
                    engine->transport_gain = 0.0f;
                    seq_rt_snap_gains(engine, deck);
                    engine->gains_need_snap = false;
                    atomic_store_explicit(&engine->actual_transport, SEQ_TRANSPORT_PLAYING, memory_order_release);
                    actual = SEQ_TRANSPORT_PLAYING;
                    // Fall through to playing logic immediately in this iteration!
                } else {
                    // Bank still prefilling from disk; output silence for this chunk.
                    rendered += chunk;
                    continue;
                }
            } else {
                // Remain stopped/paused; render test tone if enabled.
                seq_rt_render_test_tone(engine, output_channels, output_channel_count, rendered, chunk, io_touched_mask);
                rendered += chunk;
                continue;
            }
        }

        // Playing, pausing, or stopping
        if (deck == NULL) {
            engine->transport_gain = 0.0f;
            engine->gains_need_snap = true;
            atomic_store_explicit(&engine->actual_transport, SEQ_TRANSPORT_STOPPED, memory_order_release);
            atomic_store_explicit(&engine->desired_transport, SEQ_TRANSPORT_STOPPED, memory_order_release);
            seq_rt_apply_deferred_fade_restore(engine);
            rendered += chunk;
            continue;
        }

        // Test tone is strictly disabled during playback.
        if (atomic_load_explicit(&engine->test_tone_enabled, memory_order_relaxed)) {
            atomic_store_explicit(&engine->test_tone_enabled, false, memory_order_release);
            engine->test_tone_gain = 0.0f;
        }

        if (actual == SEQ_TRANSPORT_PLAYING) {
            if (desired == SEQ_TRANSPORT_PAUSED) {
                actual = SEQ_TRANSPORT_PAUSING;
                atomic_store_explicit(&engine->actual_transport, actual, memory_order_release);
            } else if (desired == SEQ_TRANSPORT_STOPPED) {
                actual = SEQ_TRANSPORT_STOPPING;
                atomic_store_explicit(&engine->actual_transport, actual, memory_order_release);
            }
        } else if (actual == SEQ_TRANSPORT_PAUSING || actual == SEQ_TRANSPORT_STOPPING) {
            if (desired == SEQ_TRANSPORT_PLAYING) {
                actual = SEQ_TRANSPORT_PLAYING;
                atomic_store_explicit(&engine->actual_transport, actual, memory_order_release);
            }
        }

        uint32_t req_gen = (uint32_t)atomic_load_explicit(&deck->requested_generation, memory_order_acquire);
        uint32_t act_gen = (uint32_t)atomic_load_explicit(&deck->active_generation, memory_order_relaxed);
        bool seek_pending = (req_gen > act_gen);
        bool ramp_down = (actual == SEQ_TRANSPORT_PAUSING || actual == SEQ_TRANSPORT_STOPPING || seek_pending);

        // If ramping down and already at 0.0, complete the transition cleanly right now.
        if (ramp_down && engine->transport_gain <= 0.0f) {
            if (actual == SEQ_TRANSPORT_PAUSING) {
                atomic_store_explicit(&engine->actual_transport, SEQ_TRANSPORT_PAUSED, memory_order_release);
                engine->gains_need_snap = true;
                seq_rt_apply_deferred_fade_restore(engine);
                continue;
            }
            if (actual == SEQ_TRANSPORT_STOPPING) {
                atomic_store_explicit(&engine->actual_transport, SEQ_TRANSPORT_STOPPED, memory_order_release);
                engine->gains_need_snap = true;
                seq_rt_apply_deferred_fade_restore(engine);
                continue;
            }
            if (seek_pending) {
                if (seq_rt_try_claim_ready_bank(deck, req_gen)) {
                    // Restore musical fade only after transport reached silence for the jump.
                    seq_rt_apply_deferred_fade_restore(engine);
                    if (stop_at_silent_boundary) {
                        if (out_boundary_hit) *out_boundary_hit = true;
                        break;
                    }
                    // Switched cleanly to the new seek bank; loop immediately to ramp back in!
                    continue;
                } else {
                    // Disk thread is still filling the new seek bank: output silence (not an underrun).
                    rendered += chunk;
                    continue;
                }
            }
        }

        int bank_idx = atomic_load_explicit(&deck->active_bank, memory_order_relaxed);
        if (bank_idx < 0 || bank_idx >= SEQ_BANK_COUNT) {
            if (seq_rt_try_claim_ready_bank(deck, 1u)) {
                bank_idx = atomic_load_explicit(&deck->active_bank, memory_order_relaxed);
            } else {
                rendered += chunk;
                continue;
            }
        }

        int64_t cur_frame = atomic_load_explicit(&deck->current_frame, memory_order_relaxed);
        int64_t frames_until_end = deck->trim_end_frame - cur_frame;
        if (frames_until_end <= 0) {
            atomic_fetch_add_explicit(&engine->song_finished_count, 1u, memory_order_release);
            SeqTransitionMode tmode = (SeqTransitionMode)atomic_load_explicit(&deck->transition_mode, memory_order_acquire);
            if (tmode == SEQ_TRANSITION_CONTINUE_TO_NEXT
                && desired == SEQ_TRANSPORT_PLAYING
                && seq_rt_try_auto_advance(engine, active_idx)) {
                if (stop_at_silent_boundary) {
                    if (out_boundary_hit) *out_boundary_hit = true;
                    break;
                }
                // Seamlessly switched to preloaded next song on exact sample boundary!
                continue;
            } else {
                engine->transport_gain = 0.0f;
                engine->gains_need_snap = true;
                atomic_store_explicit(&engine->actual_transport, SEQ_TRANSPORT_STOPPED, memory_order_release);
                atomic_store_explicit(&engine->desired_transport, SEQ_TRANSPORT_STOPPED, memory_order_release);
                seq_rt_apply_deferred_fade_restore(engine);
                rendered += chunk;
                continue;
            }
        }

        uint32_t slice = chunk;
        if ((int64_t)slice > frames_until_end) {
            slice = (uint32_t)frames_until_end;
        }

        // If ramping down, cap slice to exact number of samples to reach 0.0 so transition is sample-accurate.
        if (ramp_down && engine->ramp_frames > 0) {
            float ramp_step = 1.0f / (float)engine->ramp_frames;
            uint32_t steps_to_zero = (uint32_t)ceilf(engine->transport_gain / ramp_step);
            if (steps_to_zero < 1u) steps_to_zero = 1u;
            if (slice > steps_to_zero) {
                slice = steps_to_zero;
            }
        }

        seq_rt_mix_slice(
            engine,
            deck,
            bank_idx,
            output_channels,
            output_channel_count,
            rendered,
            slice,
            ramp_down,
            io_had_underrun,
            io_underrun_frames,
            io_touched_mask
        );

        rendered += slice;

        // Immediately finalize transition if ramp reached zero at the end of this slice.
        if (ramp_down && engine->transport_gain <= 0.0f) {
            if (actual == SEQ_TRANSPORT_PAUSING) {
                atomic_store_explicit(&engine->actual_transport, SEQ_TRANSPORT_PAUSED, memory_order_release);
                engine->gains_need_snap = true;
                seq_rt_apply_deferred_fade_restore(engine);
            } else if (actual == SEQ_TRANSPORT_STOPPING) {
                atomic_store_explicit(&engine->actual_transport, SEQ_TRANSPORT_STOPPED, memory_order_release);
                engine->gains_need_snap = true;
                seq_rt_apply_deferred_fade_restore(engine);
            } else if (seek_pending) {
                if (seq_rt_try_claim_ready_bank(deck, req_gen)) {
                    seq_rt_apply_deferred_fade_restore(engine);
                    if (stop_at_silent_boundary) {
                        if (out_boundary_hit) *out_boundary_hit = true;
                        break;
                    }
                }
            }
        }
    }

    return rendered;
}

static void seq_rt_render_resampled(
    SeqEngine *engine,
    const SeqChannelBuffer *output_channels,
    uint32_t output_channel_count,
    uint32_t frame_count,
    bool *io_had_underrun,
    uint32_t *io_underrun_frames
) {
    SeqResampler *rs = &engine->resampler;
    const uint64_t P = rs->ratio_p;
    const uint64_t Q = rs->ratio_q;

    if (atomic_exchange_explicit(&engine->resampler_flush_requested, false, memory_order_acq_rel)) {
        seq_resampler_reset_state(rs);
    }

    SeqChannelBuffer staging[SEQ_MAX_OUTPUT_CHANNELS];
    uint32_t out_pos = 0;

    while (out_pos < frame_count) {
        // Fill 48 kHz history buffer until we have at least SEQ_RESAMPLER_TAPS samples available.
        while ((rs->write_idx - rs->read_idx) < SEQ_RESAMPLER_TAPS) {
            uint32_t avail = rs->write_idx - rs->read_idx;
            if (rs->write_idx + SEQ_RESAMPLER_CHUNK_IN > SEQ_RESAMPLER_HIST_STRIDE) {
                if (avail > 0 && rs->read_idx > 0) {
                    for (uint32_t c = 0; c < output_channel_count; c++) {
                        float *ch_buf = rs->history + ((size_t)c * (size_t)SEQ_RESAMPLER_HIST_STRIDE);
                        memmove(ch_buf, ch_buf + rs->read_idx, (size_t)avail * sizeof(float));
                    }
                }
                rs->read_idx = 0;
                rs->write_idx = avail;
            }

            uint32_t space = SEQ_RESAMPLER_HIST_STRIDE - rs->write_idx;
            uint32_t remaining_out = frame_count - out_pos;
            uint64_t needed_in_u64 = (((uint64_t)remaining_out * P + rs->frac_num) / Q) + (uint64_t)SEQ_RESAMPLER_TAPS;
            uint32_t needed_in = (needed_in_u64 > (uint64_t)SEQ_RESAMPLER_HIST_STRIDE)
                ? SEQ_RESAMPLER_HIST_STRIDE
                : (uint32_t)needed_in_u64;
            uint32_t min_pull = SEQ_RESAMPLER_TAPS - avail;
            uint32_t to_pull = (needed_in > avail) ? (needed_in - avail) : min_pull;
            if (to_pull < min_pull) to_pull = min_pull;
            if (to_pull > SEQ_RESAMPLER_CHUNK_IN) to_pull = SEQ_RESAMPLER_CHUNK_IN;
            if (to_pull > space) to_pull = space;

            if (rs->drain_zeros_remaining > 0) {
                uint32_t z = (to_pull < rs->drain_zeros_remaining) ? to_pull : rs->drain_zeros_remaining;
                for (uint32_t c = 0; c < output_channel_count; c++) {
                    float *dst = rs->history + ((size_t)c * (size_t)SEQ_RESAMPLER_HIST_STRIDE) + rs->write_idx;
                    memset(dst, 0, (size_t)z * sizeof(float));
                }
                rs->write_idx += z;
                rs->drain_zeros_remaining -= z;
                continue;
            }

            for (uint32_t c = 0; c < output_channel_count; c++) {
                staging[c].data = rs->history + ((size_t)c * (size_t)SEQ_RESAMPLER_HIST_STRIDE) + rs->write_idx;
                staging[c].stride = 1u;
            }

            uint64_t touched_mask = 0;
            bool boundary_hit = false;
            uint32_t pulled = seq_rt_render_48k(
                engine,
                staging,
                output_channel_count,
                to_pull,
                true,
                io_had_underrun,
                io_underrun_frames,
                &touched_mask,
                &boundary_hit
            );

            if (pulled > 0) {
                uint64_t bits = touched_mask;
                while (bits != 0) {
                    uint32_t c = (uint32_t)__builtin_ctzll(bits);
                    bits &= (bits - 1ULL);
                    if (c < output_channel_count) {
                        uint32_t span = SEQ_RESAMPLER_TAPS + pulled;
                        if (rs->non_zero_countdown[c] < span) {
                            rs->non_zero_countdown[c] = span;
                        }
                    }
                }
                rs->write_idx += pulled;
            }

            if (boundary_hit) {
                // Insert a full FIR window of zeros at the silent boundary so the old ramp-down
                // finishes cleanly and ZERO samples from before the seek/song change remain.
                rs->drain_zeros_remaining = SEQ_RESAMPLER_TAPS;
            } else if (pulled == 0) {
                // Safety fallback: should never happen, avoid spinning.
                for (uint32_t c = 0; c < output_channel_count; c++) {
                    float *dst = rs->history + ((size_t)c * (size_t)SEQ_RESAMPLER_HIST_STRIDE) + rs->write_idx;
                    memset(dst, 0, (size_t)to_pull * sizeof(float));
                }
                rs->write_idx += to_pull;
            }
        }

        // Produce resampled output samples for all channels simultaneously using the single shared phase.
        while (out_pos < frame_count && (rs->write_idx - rs->read_idx) >= SEQ_RESAMPLER_TAPS) {
            if (rs->use_exact_phases) {
                const float *h = rs->coeffs + ((size_t)rs->frac_num * (size_t)SEQ_RESAMPLER_TAPS);
                for (uint32_t c = 0; c < output_channel_count; c++) {
                    float *dst = output_channels[c].data;
                    uint32_t stride = output_channels[c].stride;
                    if (!dst || stride == 0) continue;
                    if (rs->non_zero_countdown[c] == 0) {
                        dst[(size_t)out_pos * (size_t)stride] = 0.0f;
                    } else {
                        const float *x = rs->history + ((size_t)c * (size_t)SEQ_RESAMPLER_HIST_STRIDE) + rs->read_idx;
                        dst[(size_t)out_pos * (size_t)stride] = seq_resampler_dot128(x, h);
                    }
                }
            } else {
                double phase_pos = ((double)rs->frac_num / (double)Q) * (double)rs->num_phases;
                uint32_t p0 = (uint32_t)phase_pos;
                if (p0 >= rs->num_phases) p0 = rs->num_phases - 1u;
                float alpha = (float)(phase_pos - (double)p0);
                const float *h0 = rs->coeffs + ((size_t)p0 * (size_t)SEQ_RESAMPLER_TAPS);
                const float *h1 = rs->coeffs + ((size_t)(p0 + 1u) * (size_t)SEQ_RESAMPLER_TAPS);
                for (uint32_t c = 0; c < output_channel_count; c++) {
                    float *dst = output_channels[c].data;
                    uint32_t stride = output_channels[c].stride;
                    if (!dst || stride == 0) continue;
                    if (rs->non_zero_countdown[c] == 0) {
                        dst[(size_t)out_pos * (size_t)stride] = 0.0f;
                    } else {
                        const float *x = rs->history + ((size_t)c * (size_t)SEQ_RESAMPLER_HIST_STRIDE) + rs->read_idx;
                        dst[(size_t)out_pos * (size_t)stride] = seq_resampler_dot128_interp(x, h0, h1, alpha);
                    }
                }
            }

            rs->frac_num += P;
            uint32_t step = (uint32_t)(rs->frac_num / Q);
            rs->frac_num %= Q;
            rs->read_idx += step;

            for (uint32_t c = 0; c < output_channel_count; c++) {
                if (rs->non_zero_countdown[c] > step) {
                    rs->non_zero_countdown[c] -= step;
                } else {
                    rs->non_zero_countdown[c] = 0;
                }
            }

            out_pos++;
        }
    }
}

// ============================================================================
// Public Real-Time Render Callback (SINGLE CALLBACK, SINGLE SAMPLE CLOCK)
// Zero allocations, zero locks, zero disk I/O, zero logs, zero ObjC/Swift/ARC.
// ============================================================================

void seq_engine_render(
    SeqEngine *engine,
    const SeqChannelBuffer *output_channels,
    uint32_t output_channel_count,
    uint32_t frame_count
) {
    if (!engine || !output_channels || frame_count == 0) {
        return;
    }

    if (output_channel_count > SEQ_MAX_OUTPUT_CHANNELS) {
        output_channel_count = SEQ_MAX_OUTPUT_CHANNELS;
    }

    // seq_cst protocol with seq_wait_for_render_quiescence (prevents arm64 store-load reordering).
    atomic_fetch_add_explicit(&engine->render_epoch, 1u, memory_order_seq_cst);

#ifdef __APPLE__
    uint64_t t_start = mach_absolute_time();
#endif

    // Handle immediate stop (e.g., audio interface disconnect).
    if (atomic_exchange_explicit(&engine->immediate_stop_flag, false, memory_order_acq_rel)) {
        engine->transport_gain = 0.0f;
        engine->gains_need_snap = true;
        atomic_store_explicit(&engine->actual_transport, SEQ_TRANSPORT_STOPPED, memory_order_release);
        atomic_store_explicit(&engine->desired_transport, SEQ_TRANSPORT_STOPPED, memory_order_release);
        atomic_store_explicit(&engine->test_tone_enabled, false, memory_order_release);
        engine->test_tone_gain = 0.0f;
        seq_rt_apply_deferred_fade_restore(engine);
        if (engine->resampler.active) {
            seq_resampler_reset_state(&engine->resampler);
        }
    }

    // Handle atomic musical fade snap (e.g., when loading/switching active song).
    if (atomic_exchange_explicit(&engine->musical_fade_snap_flag, false, memory_order_acq_rel)) {
        float target = seq_atomic_load_float(&engine->musical_fade_target_bits);
        engine->musical_fade_current = target;
        seq_atomic_store_float(&engine->musical_fade_current_bits, target);
    }

    bool callback_had_underrun = false;
    uint32_t callback_underrun_frames = 0;

    if (!engine->resampler.active) {
        // Native 48 kHz path: converter is completely bypassed (bit-for-bit untouched).
        (void)seq_rt_render_48k(
            engine,
            output_channels,
            output_channel_count,
            frame_count,
            false,
            &callback_had_underrun,
            &callback_underrun_frames,
            NULL,
            NULL
        );
    } else {
        // Non-48 kHz path: single post-mix polyphase converter for all channels simultaneously.
        seq_rt_render_resampled(
            engine,
            output_channels,
            output_channel_count,
            frame_count,
            &callback_had_underrun,
            &callback_underrun_frames
        );
    }

    // Update diagnostics atomically (zero locks).
    atomic_fetch_add_explicit(&engine->total_callbacks, 1u, memory_order_relaxed);
    atomic_fetch_add_explicit(&engine->total_frames_rendered, (uint64_t)frame_count, memory_order_relaxed);
    if (callback_had_underrun) {
        atomic_fetch_add_explicit(&engine->underrun_count, 1u, memory_order_relaxed);
        atomic_fetch_add_explicit(&engine->underrun_frames, (uint64_t)callback_underrun_frames, memory_order_relaxed);
    }

#ifdef __APPLE__
    uint64_t t_end = mach_absolute_time();
    uint64_t elapsed_ns = (uint64_t)((double)(t_end - t_start) * engine->mach_ns_per_tick);
    atomic_store_explicit(&engine->last_callback_ns, elapsed_ns, memory_order_relaxed);
    uint_fast64_t prev_max = atomic_load_explicit(&engine->max_callback_ns, memory_order_relaxed);
    while (elapsed_ns > (uint64_t)prev_max) {
        if (atomic_compare_exchange_weak_explicit(
                &engine->max_callback_ns,
                &prev_max,
                (uint_fast64_t)elapsed_ns,
                memory_order_relaxed,
                memory_order_relaxed)) {
            break;
        }
    }
#endif

    atomic_fetch_add_explicit(&engine->render_epoch, 1u, memory_order_seq_cst);
}

// ============================================================================
// Lifecycle & Control Thread API (non-RT)
// ============================================================================

static void seq_free_staged_tracks(SeqStagedTrack *staged, uint32_t count) {
    if (!staged) return;
    for (uint32_t t = 0; t < count; t++) {
        if (staged[t].fd >= 0) {
            close(staged[t].fd);
            staged[t].fd = -1;
        }
        for (int b = 0; b < SEQ_BANK_COUNT; b++) {
            if (staged[t].bank_buffers[b] != NULL) {
                free(staged[t].bank_buffers[b]);
                staged[t].bank_buffers[b] = NULL;
            }
        }
    }
    free(staged);
}

static void seq_free_deck_resources_locked(SeqDeck *deck) {
    for (uint32_t t = 0; t < SEQ_MAX_TRACKS; t++) {
        SeqTrackSlot *track = &deck->tracks[t];
        if (track->fd >= 0) {
            close(track->fd);
            track->fd = -1;
        }
        for (int b = 0; b < SEQ_BANK_COUNT; b++) {
            if (track->banks[b].buffer != NULL) {
                free(track->banks[b].buffer);
                track->banks[b].buffer = NULL;
            }
            atomic_store_explicit(&track->banks[b].read_pos, 0, memory_order_relaxed);
            atomic_store_explicit(&track->banks[b].write_pos, 0, memory_order_relaxed);
            atomic_store_explicit(&track->banks[b].reached_eof, false, memory_order_relaxed);
        }
        track->channel_count = 0;
        track->data_offset_bytes = 0;
        track->total_frames = 0;
        atomic_store_explicit(&track->packed_route, seq_pack_route(SEQ_ROUTE_UNASSIGNED, 255, 255), memory_order_relaxed);
        track->active_packed_route = seq_pack_route(SEQ_ROUTE_UNASSIGNED, 255, 255);
        track->active_is_cue_signal = false;
        track->current_gain = 0.0f;
        atomic_store_explicit(&track->peak_bits, 0, memory_order_relaxed);
        atomic_store_explicit(&track->clip_latched, false, memory_order_relaxed);
        atomic_store_explicit(&track->read_error_reason, SEQ_READ_ERROR_NONE, memory_order_relaxed);
        atomic_store_explicit(&track->read_error_errno, 0, memory_order_relaxed);
    }

    deck->track_count = 0;
    deck->trim_start_frame = 0;
    deck->trim_end_frame = 0;
    atomic_store_explicit(&deck->requested_generation, 0, memory_order_relaxed);
    atomic_store_explicit(&deck->seek_target_frame, 0, memory_order_relaxed);
    atomic_store_explicit(&deck->active_bank, -1, memory_order_relaxed);
    atomic_store_explicit(&deck->active_generation, 0, memory_order_relaxed);
    atomic_store_explicit(&deck->current_frame, 0, memory_order_relaxed);
    atomic_store_explicit(&deck->read_error_track_mask, 0, memory_order_relaxed);
    for (int b = 0; b < SEQ_BANK_COUNT; b++) {
        atomic_store_explicit(&deck->bank_meta[b].state, SEQ_BANK_FREE, memory_order_relaxed);
        atomic_store_explicit(&deck->bank_meta[b].generation, 0, memory_order_relaxed);
        atomic_store_explicit(&deck->bank_meta[b].start_frame, 0, memory_order_relaxed);
    }
    atomic_store_explicit(&deck->state, SEQ_DECK_EMPTY, memory_order_seq_cst);
}

static bool seq_wait_for_render_quiescence(SeqEngine *engine) {
    uint32_t timeout_ms = (uint32_t)atomic_load_explicit(&engine->quiescence_timeout_ms, memory_order_relaxed);
    if (timeout_ms == 0) {
        timeout_ms = SEQ_DEFAULT_QUIESCENCE_TIMEOUT_MS;
    }

    struct timeval now;
    gettimeofday(&now, NULL);
    uint64_t start_us = (uint64_t)now.tv_sec * 1000000ULL + (uint64_t)now.tv_usec;
    uint64_t deadline_us = start_us + (uint64_t)timeout_ms * 1000ULL;

    // Wait until any in-flight RT callback exits (render_epoch is even) with seq_cst ordering.
    while (true) {
        uint64_t epoch = (uint64_t)atomic_load_explicit(&engine->render_epoch, memory_order_seq_cst);
        if ((epoch & 1u) == 0u) {
            return true;
        }
        gettimeofday(&now, NULL);
        uint64_t cur_us = (uint64_t)now.tv_sec * 1000000ULL + (uint64_t)now.tv_usec;
        if (cur_us >= deadline_us) {
            return false;
        }
        usleep(500);
    }
}

SeqEngine *seq_engine_create(SeqEngineConfig config) {
    SeqEngine *engine = (SeqEngine *)calloc(1, sizeof(SeqEngine));
    if (!engine) {
        return NULL;
    }

    uint32_t ring_frames = config.ring_buffer_frames > 0
        ? seq_next_power_of_two(config.ring_buffer_frames)
        : SEQ_DEFAULT_RING_BUFFER_FRAMES;
    uint32_t ramp_frames = config.ramp_frames > 0 ? config.ramp_frames : SEQ_DEFAULT_RAMP_FRAMES;
    uint32_t chunk_frames = config.disk_chunk_frames > 0 ? config.disk_chunk_frames : SEQ_DEFAULT_DISK_CHUNK_FRAMES;
    if (chunk_frames > ring_frames) {
        chunk_frames = ring_frames;
    }

    engine->ring_buffer_frames = ring_frames;
    engine->ring_buffer_mask = ring_frames - 1u;
    engine->ramp_frames = ramp_frames;
    engine->disk_chunk_frames = chunk_frames;

    atomic_init(&engine->active_deck_index, -1);
    atomic_init(&engine->preloaded_deck_index, -1);
    atomic_init(&engine->desired_transport, SEQ_TRANSPORT_STOPPED);
    atomic_init(&engine->immediate_stop_flag, false);
    atomic_init(&engine->actual_transport, SEQ_TRANSPORT_STOPPED);
    engine->transport_gain = 0.0f;
    engine->gains_need_snap = true;

    atomic_init(&engine->musical_fade_target_bits, seq_float_to_bits(1.0f));
    atomic_init(&engine->musical_fade_step_bits, seq_float_to_bits(1.0f / (float)ramp_frames));
    atomic_init(&engine->musical_fade_current_bits, seq_float_to_bits(1.0f));
    atomic_init(&engine->musical_fade_snap_flag, false);
    atomic_init(&engine->restore_musical_fade_when_silent, false);
    engine->musical_fade_current = 1.0f;

    // Initialize master fader at unity (0 dB) and lock-free metering disabled until observed.
    atomic_init(&engine->master_target_gain_bits, seq_float_to_bits(1.0f));
    engine->master_current_gain = 1.0f;
    atomic_init(&engine->metering_enabled, false);
    atomic_init(&engine->master_peak_bits, 0);
    atomic_init(&engine->master_clip_latched, false);

    atomic_init(&engine->test_tone_enabled, false);
    atomic_init(&engine->test_tone_channel, 0);
    atomic_init(&engine->test_tone_freq_bits, seq_float_to_bits(1000.0f));
    atomic_init(&engine->test_tone_amp_bits, seq_float_to_bits(0.1f));
    atomic_init(&engine->test_tone_remaining_frames, 0);
    engine->test_tone_phase = 0.0;
    engine->test_tone_gain = 0.0f;

    atomic_init(&engine->song_finished_count, 0);
    atomic_init(&engine->auto_advanced_count, 0);
    atomic_init(&engine->underrun_count, 0);
    atomic_init(&engine->underrun_frames, 0);
    atomic_init(&engine->total_callbacks, 0);
    atomic_init(&engine->total_frames_rendered, 0);
    atomic_init(&engine->min_buffer_fill_frames, ring_frames);
    atomic_init(&engine->last_callback_ns, 0);
    atomic_init(&engine->max_callback_ns, 0);

    atomic_init(&engine->disk_read_error_count, 0);
    atomic_init(&engine->last_disk_read_error_deck, -1);
    atomic_init(&engine->last_disk_read_error_track_index, -1);
    atomic_init(&engine->last_disk_read_error_reason, SEQ_READ_ERROR_NONE);
    atomic_init(&engine->last_disk_read_error_errno, 0);

    atomic_init(&engine->render_epoch, 0);
    atomic_init(&engine->quiescence_timeout_ms, SEQ_DEFAULT_QUIESCENCE_TIMEOUT_MS);

    // Pre-allocate single post-mix resampler memory once (zero RT allocations).
    atomic_init(&engine->configured_output_sample_rate, (uint_fast32_t)SEQ_SAMPLE_RATE);
    atomic_init(&engine->resampler_flush_requested, false);
    {
        void *coeffs_mem = NULL;
        void *history_mem = NULL;
        size_t coeffs_bytes = (size_t)(SEQ_RESAMPLER_MAX_PHASES + 1u) * (size_t)SEQ_RESAMPLER_TAPS * sizeof(float);
        size_t history_bytes = (size_t)SEQ_MAX_OUTPUT_CHANNELS * (size_t)SEQ_RESAMPLER_HIST_STRIDE * sizeof(float);
        if (posix_memalign(&coeffs_mem, 16, coeffs_bytes) != 0 || posix_memalign(&history_mem, 16, history_bytes) != 0) {
            free(coeffs_mem);
            free(history_mem);
            free(engine);
            return NULL;
        }
        memset(coeffs_mem, 0, coeffs_bytes);
        memset(history_mem, 0, history_bytes);
        engine->resampler.coeffs = (float *)coeffs_mem;
        engine->resampler.history = (float *)history_mem;
        seq_resampler_build_coeffs(&engine->resampler, (uint32_t)SEQ_SAMPLE_RATE);
    }

#ifdef __APPLE__
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    engine->mach_ns_per_tick = (tb.denom > 0) ? ((double)tb.numer / (double)tb.denom) : 1.0;
#else
    engine->mach_ns_per_tick = 1.0;
#endif

    for (int d = 0; d < SEQ_DECK_COUNT; d++) {
        SeqDeck *deck = &engine->decks[d];
        atomic_init(&deck->state, SEQ_DECK_EMPTY);
        atomic_init(&deck->transition_mode, SEQ_TRANSITION_WAIT_AT_NEXT);
        atomic_init(&deck->requested_generation, 0);
        atomic_init(&deck->seek_target_frame, 0);
        atomic_init(&deck->active_bank, -1);
        atomic_init(&deck->active_generation, 0);
        atomic_init(&deck->current_frame, 0);
        atomic_init(&deck->read_error_track_mask, 0);
        for (int b = 0; b < SEQ_BANK_COUNT; b++) {
            atomic_init(&deck->bank_meta[b].state, SEQ_BANK_FREE);
            atomic_init(&deck->bank_meta[b].generation, 0);
            atomic_init(&deck->bank_meta[b].start_frame, 0);
        }
        for (uint32_t t = 0; t < SEQ_MAX_TRACKS; t++) {
            uint32_t unassigned = seq_pack_route(SEQ_ROUTE_UNASSIGNED, 255, 255);
            deck->tracks[t].fd = -1;
            atomic_init(&deck->tracks[t].packed_route, unassigned);
            atomic_init(&deck->tracks[t].is_cue_signal, false);
            deck->tracks[t].active_packed_route = unassigned;
            deck->tracks[t].active_is_cue_signal = false;
            atomic_init(&deck->tracks[t].target_gain_bits, seq_float_to_bits(1.0f));
            atomic_init(&deck->tracks[t].peak_bits, 0);
            atomic_init(&deck->tracks[t].clip_latched, false);
            atomic_init(&deck->tracks[t].read_error_reason, SEQ_READ_ERROR_NONE);
            atomic_init(&deck->tracks[t].read_error_errno, 0);
            for (int b = 0; b < SEQ_BANK_COUNT; b++) {
                atomic_init(&deck->tracks[t].banks[b].read_pos, 0);
                atomic_init(&deck->tracks[t].banks[b].write_pos, 0);
                atomic_init(&deck->tracks[t].banks[b].reached_eof, false);
            }
        }
    }

    pthread_mutex_init(&engine->disk_mutex, NULL);
    pthread_cond_init(&engine->disk_cond, NULL);
    pthread_cond_init(&engine->prefill_cond, NULL);
    engine->disk_should_exit = false;

    if (pthread_create(&engine->disk_thread, NULL, seq_disk_thread_main, engine) == 0) {
        engine->disk_thread_started = true;
    }

    return engine;
}

void seq_engine_destroy(SeqEngine *engine) {
    if (!engine) return;

    seq_engine_stop(engine, true);
    atomic_store_explicit(&engine->active_deck_index, -1, memory_order_seq_cst);
    atomic_store_explicit(&engine->preloaded_deck_index, -1, memory_order_seq_cst);
    for (int d = 0; d < SEQ_DECK_COUNT; d++) {
        atomic_store_explicit(&engine->decks[d].state, SEQ_DECK_RETIRING, memory_order_seq_cst);
    }

    bool quiescent = seq_wait_for_render_quiescence(engine);

    pthread_mutex_lock(&engine->disk_mutex);
    engine->disk_should_exit = true;
    pthread_cond_broadcast(&engine->disk_cond);
    pthread_cond_broadcast(&engine->prefill_cond);
    pthread_mutex_unlock(&engine->disk_mutex);

    if (engine->disk_thread_started) {
        pthread_join(engine->disk_thread, NULL);
        engine->disk_thread_started = false;
    }

    if (!quiescent) {
        // Do not free memory while an RT callback is still in flight.
        return;
    }

    pthread_mutex_lock(&engine->disk_mutex);
    for (int d = 0; d < SEQ_DECK_COUNT; d++) {
        seq_free_deck_resources_locked(&engine->decks[d]);
    }
    pthread_mutex_unlock(&engine->disk_mutex);

    pthread_cond_destroy(&engine->prefill_cond);
    pthread_cond_destroy(&engine->disk_cond);
    pthread_mutex_destroy(&engine->disk_mutex);
    free(engine->resampler.coeffs);
    free(engine->resampler.history);
    free(engine);
}

int32_t seq_engine_configure_output_sample_rate(SeqEngine *engine, uint32_t output_sample_rate_hz) {
    if (!engine || output_sample_rate_hz < SEQ_MIN_OUTPUT_SAMPLE_RATE || output_sample_rate_hz > SEQ_MAX_OUTPUT_SAMPLE_RATE) {
        return SEQ_ERR_INVALID_ARGUMENT;
    }

    if (!seq_wait_for_render_quiescence(engine)) {
        return SEQ_ERR_QUIESCENCE_TIMEOUT;
    }

    seq_resampler_build_coeffs(&engine->resampler, output_sample_rate_hz);
    atomic_store_explicit(&engine->configured_output_sample_rate, (uint_fast32_t)output_sample_rate_hz, memory_order_release);
    atomic_store_explicit(&engine->resampler_flush_requested, true, memory_order_release);
    return SEQ_ERR_OK;
}

uint32_t seq_engine_get_output_sample_rate(SeqEngine *engine) {
    if (!engine) return (uint32_t)SEQ_SAMPLE_RATE;
    return (uint32_t)atomic_load_explicit(&engine->configured_output_sample_rate, memory_order_acquire);
}

bool seq_engine_is_resampling_active(SeqEngine *engine) {
    if (!engine) return false;
    return seq_engine_get_output_sample_rate(engine) != (uint32_t)SEQ_SAMPLE_RATE;
}

void seq_engine_flush_resampler(SeqEngine *engine) {
    if (!engine) return;
    atomic_store_explicit(&engine->resampler_flush_requested, true, memory_order_release);
}

int32_t seq_engine_load_deck(
    SeqEngine *engine,
    int32_t deck_index,
    const SeqTrackLoadSpec *tracks,
    uint32_t track_count,
    int64_t trim_start_frame,
    int64_t trim_end_frame,
    SeqTransitionMode transition_mode,
    bool activate_immediately,
    uint32_t stop_ramp_timeout_ms,
    int32_t *out_failed_track_index,
    char *error_buffer,
    size_t error_buffer_size
) {
    if (out_failed_track_index) {
        *out_failed_track_index = -1;
    }
    if (!engine || deck_index < 0 || deck_index >= SEQ_DECK_COUNT) {
        if (error_buffer && error_buffer_size > 0) {
            snprintf(error_buffer, error_buffer_size, "Índice de deck inválido.");
        }
        return SEQ_ERR_INVALID_ARGUMENT;
    }
    if (track_count > SEQ_MAX_TRACKS) {
        if (error_buffer && error_buffer_size > 0) {
            snprintf(error_buffer, error_buffer_size, "Demasiadas pistas (%u; máximo %d).", track_count, SEQ_MAX_TRACKS);
        }
        return SEQ_ERR_TOO_MANY_TRACKS;
    }
    if (track_count > 0 && !tracks) {
        if (error_buffer && error_buffer_size > 0) {
            snprintf(error_buffer, error_buffer_size, "Lista de pistas nula.");
        }
        return SEQ_ERR_INVALID_ARGUMENT;
    }
    if (trim_start_frame < 0 || trim_end_frame < trim_start_frame) {
        if (error_buffer && error_buffer_size > 0) {
            snprintf(error_buffer, error_buffer_size, "Rango de inicio/final inválido.");
        }
        return SEQ_ERR_INVALID_TRIM;
    }

    // Never preload over the deck that is currently active.
    if (!activate_immediately) {
        int cur_active = atomic_load_explicit(&engine->active_deck_index, memory_order_seq_cst);
        if (cur_active == deck_index) {
            if (error_buffer && error_buffer_size > 0) {
                snprintf(error_buffer, error_buffer_size, "No se puede precargar sobre el deck que está sonando.");
            }
            return SEQ_ERR_DECK_IS_ACTIVE;
        }
    }

    // Phase 1: Validate, open all WAV files, verify length >= trim_end_frame, and allocate buffers
    // BEFORE stopping or releasing the existing song/deck.
    SeqStagedTrack *staged = NULL;
    if (track_count > 0) {
        staged = (SeqStagedTrack *)calloc(track_count, sizeof(SeqStagedTrack));
        if (!staged) {
            if (error_buffer && error_buffer_size > 0) {
                snprintf(error_buffer, error_buffer_size, "Memoria insuficiente para preparar la canción.");
            }
            return SEQ_ERR_TRACK_INVALID;
        }
        for (uint32_t t = 0; t < track_count; t++) {
            staged[t].fd = -1;
        }
    }

    bool ok = true;
    for (uint32_t t = 0; t < track_count; t++) {
        const SeqTrackLoadSpec *spec = &tracks[t];
        const char *track_name = (spec->track_name && spec->track_name[0] != '\0') ? spec->track_name : "sin nombre";

        if (!spec->file_path) {
            if (out_failed_track_index) *out_failed_track_index = (int32_t)t;
            if (error_buffer && error_buffer_size > 0) {
                snprintf(error_buffer, error_buffer_size, "Ruta de archivo nula en la pista «%s».", track_name);
            }
            ok = false;
            break;
        }

        int fd = open(spec->file_path, O_RDONLY);
        if (fd < 0) {
            if (out_failed_track_index) *out_failed_track_index = (int32_t)t;
            if (error_buffer && error_buffer_size > 0) {
                snprintf(error_buffer, error_buffer_size, "No se pudo abrir el archivo de la pista «%s»: %s", track_name, strerror(errno));
            }
            ok = false;
            break;
        }

        uint32_t parsed_ch = 0;
        int64_t data_offset = 0;
        int64_t total_frames = 0;
        if (!seq_parse_pcm48k_wav(fd, &parsed_ch, &data_offset, &total_frames, error_buffer, error_buffer_size)) {
            close(fd);
            if (out_failed_track_index) *out_failed_track_index = (int32_t)t;
            ok = false;
            break;
        }

        // Reject files shorter than trim_end_frame (truncated or incomplete WAV in library).
        if (total_frames < trim_end_frame) {
            close(fd);
            if (out_failed_track_index) *out_failed_track_index = (int32_t)t;
            if (error_buffer && error_buffer_size > 0) {
                snprintf(
                    error_buffer,
                    error_buffer_size,
                    "La pista «%s» es más corta de lo necesario (tiene %lld muestras y se requieren al menos %lld).",
                    track_name,
                    (long long)total_frames,
                    (long long)trim_end_frame
                );
            }
            ok = false;
            break;
        }

        staged[t].fd = fd;
        staged[t].channel_count = parsed_ch;
        staged[t].data_offset_bytes = data_offset;
        staged[t].total_frames = total_frames;
        staged[t].packed_route = seq_pack_route(
            spec->route_mode,
            spec->route_left_channel_zero_based,
            spec->route_right_channel_zero_based
        );
        staged[t].is_cue_signal = spec->is_cue_signal;
        staged[t].target_gain = seq_clampf(spec->target_gain, 0.0f, SEQ_MAX_TRACK_GAIN);

        size_t samples_per_bank = (size_t)engine->ring_buffer_frames * (size_t)parsed_ch;
        for (int b = 0; b < SEQ_BANK_COUNT; b++) {
            float *buf = (float *)calloc(samples_per_bank, sizeof(float));
            if (!buf) {
                if (out_failed_track_index) *out_failed_track_index = (int32_t)t;
                if (error_buffer && error_buffer_size > 0) {
                    snprintf(error_buffer, error_buffer_size, "Memoria insuficiente al asignar buffer circular para la pista «%s».", track_name);
                }
                ok = false;
                break;
            }
            staged[t].bank_buffers[b] = buf;
        }
        if (!ok) {
            break;
        }
    }

    if (!ok) {
        seq_free_staged_tracks(staged, track_count);
        return SEQ_ERR_TRACK_INVALID;
    }

    // Phase 2: All new tracks are valid and ready. Now safely detach target deck.
    SeqDeck *deck = &engine->decks[deck_index];
    bool decks_to_free[SEQ_DECK_COUNT];
    for (int d = 0; d < SEQ_DECK_COUNT; d++) {
        decks_to_free[d] = false;
    }
    decks_to_free[deck_index] = true;

    if (activate_immediately) {
        // Smoothly ramp down any active playback before swapping active song.
        (void)seq_engine_stop_and_wait_for_ramp(engine, stop_ramp_timeout_ms);

        // Detach the target deck and any other deck that is currently active (e.g., if
        // an auto-advance happened before or while stopping), preserving any valid
        // preloaded song on an inactive deck. Re-verify after quiescence in case an
        // in-flight callback auto-advanced before exiting.
        while (true) {
            int cur_active = atomic_exchange_explicit(&engine->active_deck_index, -1, memory_order_seq_cst);
            if (cur_active >= 0 && cur_active < SEQ_DECK_COUNT && cur_active != deck_index) {
                decks_to_free[cur_active] = true;
                atomic_store_explicit(&engine->decks[cur_active].state, SEQ_DECK_RETIRING, memory_order_seq_cst);
            }

            int expected_preload = deck_index;
            (void)atomic_compare_exchange_strong_explicit(
                &engine->preloaded_deck_index,
                &expected_preload,
                -1,
                memory_order_seq_cst,
                memory_order_seq_cst
            );

            for (int d = 0; d < SEQ_DECK_COUNT; d++) {
                if (d == deck_index) {
                    atomic_store_explicit(&engine->decks[d].state, SEQ_DECK_RETIRING, memory_order_seq_cst);
                } else {
                    SeqDeckState ds = (SeqDeckState)atomic_load_explicit(&engine->decks[d].state, memory_order_seq_cst);
                    if (ds == SEQ_DECK_ACTIVE || ds == SEQ_DECK_RETIRING) {
                        decks_to_free[d] = true;
                        atomic_store_explicit(&engine->decks[d].state, SEQ_DECK_RETIRING, memory_order_seq_cst);
                        int exp_pre = d;
                        (void)atomic_compare_exchange_strong_explicit(
                            &engine->preloaded_deck_index,
                            &exp_pre,
                            -1,
                            memory_order_seq_cst,
                            memory_order_seq_cst
                        );
                    }
                }
            }

            // Wait for any in-flight RT callback to exit before freeing old deck memory.
            if (!seq_wait_for_render_quiescence(engine)) {
                // Timeout expired: DO NOT free old deck memory; release only newly staged buffers.
                seq_free_staged_tracks(staged, track_count);
                if (error_buffer && error_buffer_size > 0) {
                    snprintf(error_buffer, error_buffer_size, "El callback de audio no quedó libre dentro del plazo de espera; no se liberó la memoria del deck.");
                }
                return SEQ_ERR_QUIESCENCE_TIMEOUT;
            }

            bool needs_another_pass = false;
            if (atomic_load_explicit(&engine->active_deck_index, memory_order_seq_cst) != -1) {
                needs_another_pass = true;
            }
            if (!needs_another_pass) {
                for (int d = 0; d < SEQ_DECK_COUNT; d++) {
                    SeqDeckState ds = (SeqDeckState)atomic_load_explicit(&engine->decks[d].state, memory_order_seq_cst);
                    if (ds == SEQ_DECK_ACTIVE) {
                        needs_another_pass = true;
                        break;
                    }
                    if (d != deck_index && ds == SEQ_DECK_RETIRING && !decks_to_free[d]) {
                        needs_another_pass = true;
                        break;
                    }
                }
            }
            if (!needs_another_pass) {
                break;
            }
        }
    } else {
        // Preloading into inactive deck: atomically claim deck only if NOT active.
        while (true) {
            int cur_active = atomic_load_explicit(&engine->active_deck_index, memory_order_seq_cst);
            if (cur_active == deck_index) {
                seq_free_staged_tracks(staged, track_count);
                if (error_buffer && error_buffer_size > 0) {
                    snprintf(error_buffer, error_buffer_size, "El deck pasó a estar activo durante la precarga.");
                }
                return SEQ_ERR_DECK_IS_ACTIVE;
            }

            int state = atomic_load_explicit(&deck->state, memory_order_seq_cst);
            if (state == SEQ_DECK_ACTIVE) {
                seq_free_staged_tracks(staged, track_count);
                if (error_buffer && error_buffer_size > 0) {
                    snprintf(error_buffer, error_buffer_size, "El deck pasó a estar activo durante la precarga.");
                }
                return SEQ_ERR_DECK_IS_ACTIVE;
            }
            if (state == SEQ_DECK_RETIRING) {
                break;
            }
            int expected = state;
            if (atomic_compare_exchange_strong_explicit(
                    &deck->state,
                    &expected,
                    SEQ_DECK_RETIRING,
                    memory_order_seq_cst,
                    memory_order_seq_cst)) {
                break;
            }
        }

        int expected_preload = deck_index;
        (void)atomic_compare_exchange_strong_explicit(
            &engine->preloaded_deck_index,
            &expected_preload,
            -1,
            memory_order_seq_cst,
            memory_order_seq_cst
        );

        // Wait for any in-flight RT callback to exit before freeing old deck memory.
        if (!seq_wait_for_render_quiescence(engine)) {
            // Timeout expired: DO NOT free old deck memory; release only newly staged buffers.
            seq_free_staged_tracks(staged, track_count);
            if (error_buffer && error_buffer_size > 0) {
                snprintf(error_buffer, error_buffer_size, "El callback de audio no quedó libre dentro del plazo de espera; no se liberó la memoria del deck.");
            }
            return SEQ_ERR_QUIESCENCE_TIMEOUT;
        }
    }

    // Phase 3: Commit staged tracks under disk_mutex and activate/preload.
    pthread_mutex_lock(&engine->disk_mutex);

    for (int d = 0; d < SEQ_DECK_COUNT; d++) {
        if (decks_to_free[d]) {
            seq_free_deck_resources_locked(&engine->decks[d]);
        }
    }

    for (uint32_t t = 0; t < track_count; t++) {
        SeqTrackSlot *slot = &deck->tracks[t];
        slot->fd = staged[t].fd;
        slot->channel_count = staged[t].channel_count;
        slot->data_offset_bytes = staged[t].data_offset_bytes;
        slot->total_frames = staged[t].total_frames;
        atomic_store_explicit(&slot->packed_route, staged[t].packed_route, memory_order_relaxed);
        atomic_store_explicit(&slot->is_cue_signal, staged[t].is_cue_signal, memory_order_relaxed);
        slot->active_packed_route = staged[t].packed_route;
        slot->active_is_cue_signal = staged[t].is_cue_signal;
        seq_atomic_store_float(&slot->target_gain_bits, staged[t].target_gain);
        slot->current_gain = staged[t].target_gain;
        atomic_store_explicit(&slot->peak_bits, 0, memory_order_relaxed);
        atomic_store_explicit(&slot->clip_latched, false, memory_order_relaxed);
        atomic_store_explicit(&slot->read_error_reason, SEQ_READ_ERROR_NONE, memory_order_relaxed);
        atomic_store_explicit(&slot->read_error_errno, 0, memory_order_relaxed);

        for (int b = 0; b < SEQ_BANK_COUNT; b++) {
            slot->banks[b].buffer = staged[t].bank_buffers[b];
            atomic_store_explicit(&slot->banks[b].read_pos, 0, memory_order_relaxed);
            atomic_store_explicit(&slot->banks[b].write_pos, 0, memory_order_relaxed);
            atomic_store_explicit(&slot->banks[b].reached_eof, false, memory_order_relaxed);
        }
    }
    free(staged); // Ownership of fds and bank buffers moved to deck->tracks.

    deck->track_count = track_count;
    deck->trim_start_frame = trim_start_frame;
    deck->trim_end_frame = trim_end_frame;
    atomic_store_explicit(&deck->transition_mode, transition_mode, memory_order_release);
    atomic_store_explicit(&deck->active_bank, -1, memory_order_relaxed);
    atomic_store_explicit(&deck->active_generation, 0, memory_order_relaxed);
    atomic_store_explicit(&deck->current_frame, trim_start_frame, memory_order_relaxed);
    atomic_store_explicit(&deck->seek_target_frame, trim_start_frame, memory_order_relaxed);
    atomic_store_explicit(&deck->read_error_track_mask, 0, memory_order_relaxed);
    atomic_store_explicit(&deck->requested_generation, 1u, memory_order_release);

    if (activate_immediately) {
        atomic_store_explicit(&deck->state, SEQ_DECK_ACTIVE, memory_order_seq_cst);
        atomic_store_explicit(&engine->active_deck_index, deck_index, memory_order_seq_cst);
        // Reset musical fade to full unity for newly loaded active song (RT thread snaps cleanly).
        atomic_store_explicit(&engine->restore_musical_fade_when_silent, false, memory_order_release);
        seq_atomic_store_float(&engine->musical_fade_target_bits, 1.0f);
        seq_atomic_store_float(&engine->musical_fade_current_bits, 1.0f);
        atomic_store_explicit(&engine->musical_fade_snap_flag, true, memory_order_release);
        atomic_store_explicit(&engine->resampler_flush_requested, true, memory_order_release);
    } else {
        atomic_store_explicit(&deck->state, SEQ_DECK_PRELOADED, memory_order_seq_cst);
        atomic_store_explicit(&engine->preloaded_deck_index, deck_index, memory_order_seq_cst);
    }

    pthread_cond_signal(&engine->disk_cond);
    pthread_mutex_unlock(&engine->disk_mutex);
    return SEQ_ERR_OK;
}

int32_t seq_engine_unload_deck(SeqEngine *engine, int32_t deck_index) {
    if (!engine || deck_index < 0 || deck_index >= SEQ_DECK_COUNT) {
        return SEQ_ERR_INVALID_ARGUMENT;
    }

    if (atomic_load_explicit(&engine->active_deck_index, memory_order_seq_cst) == deck_index) {
        seq_engine_stop(engine, true);
        atomic_store_explicit(&engine->active_deck_index, -1, memory_order_seq_cst);
    }
    int expected_preload = deck_index;
    (void)atomic_compare_exchange_strong_explicit(
        &engine->preloaded_deck_index,
        &expected_preload,
        -1,
        memory_order_seq_cst,
        memory_order_seq_cst
    );
    atomic_store_explicit(&engine->decks[deck_index].state, SEQ_DECK_RETIRING, memory_order_seq_cst);

    if (!seq_wait_for_render_quiescence(engine)) {
        // Do not free memory if an RT callback did not exit within timeout.
        return SEQ_ERR_QUIESCENCE_TIMEOUT;
    }

    pthread_mutex_lock(&engine->disk_mutex);
    seq_free_deck_resources_locked(&engine->decks[deck_index]);
    pthread_mutex_unlock(&engine->disk_mutex);
    return SEQ_ERR_OK;
}

int32_t seq_engine_unload_inactive_deck(SeqEngine *engine, int32_t deck_index) {
    if (!engine || deck_index < 0 || deck_index >= SEQ_DECK_COUNT) {
        return SEQ_ERR_INVALID_ARGUMENT;
    }

    SeqDeck *deck = &engine->decks[deck_index];
    while (true) {
        if (atomic_load_explicit(&engine->active_deck_index, memory_order_seq_cst) == deck_index) {
            return SEQ_ERR_DECK_IS_ACTIVE;
        }
        int state = atomic_load_explicit(&deck->state, memory_order_seq_cst);
        if (state == SEQ_DECK_ACTIVE) {
            return SEQ_ERR_DECK_IS_ACTIVE;
        }
        if (state == SEQ_DECK_RETIRING) {
            break;
        }
        int expected = state;
        if (atomic_compare_exchange_strong_explicit(
                &deck->state,
                &expected,
                SEQ_DECK_RETIRING,
                memory_order_seq_cst,
                memory_order_seq_cst)) {
            break;
        }
    }

    int expected_preload = deck_index;
    (void)atomic_compare_exchange_strong_explicit(
        &engine->preloaded_deck_index,
        &expected_preload,
        -1,
        memory_order_seq_cst,
        memory_order_seq_cst
    );

    if (!seq_wait_for_render_quiescence(engine)) {
        return SEQ_ERR_QUIESCENCE_TIMEOUT;
    }

    pthread_mutex_lock(&engine->disk_mutex);
    seq_free_deck_resources_locked(deck);
    pthread_mutex_unlock(&engine->disk_mutex);
    return SEQ_ERR_OK;
}

bool seq_engine_set_active_deck(SeqEngine *engine, int32_t deck_index) {
    if (!engine) return false;
    if (deck_index < 0 || deck_index >= SEQ_DECK_COUNT) {
        atomic_store_explicit(&engine->active_deck_index, -1, memory_order_seq_cst);
        return true;
    }

    SeqDeck *deck = &engine->decks[deck_index];
    SeqDeckState ds = (SeqDeckState)atomic_load_explicit(&deck->state, memory_order_seq_cst);
    if (ds != SEQ_DECK_PRELOADED && ds != SEQ_DECK_ACTIVE) {
        // Never activate an empty or retiring deck.
        return false;
    }

    atomic_store_explicit(&deck->state, SEQ_DECK_ACTIVE, memory_order_seq_cst);
    int old_active = atomic_exchange_explicit(&engine->active_deck_index, deck_index, memory_order_seq_cst);
    if (old_active >= 0 && old_active < SEQ_DECK_COUNT && old_active != deck_index) {
        atomic_store_explicit(&engine->decks[old_active].state, SEQ_DECK_RETIRING, memory_order_seq_cst);
    }
    int expected_preload = deck_index;
    (void)atomic_compare_exchange_strong_explicit(
        &engine->preloaded_deck_index,
        &expected_preload,
        -1,
        memory_order_seq_cst,
        memory_order_seq_cst
    );
    atomic_store_explicit(&engine->restore_musical_fade_when_silent, false, memory_order_release);
    seq_atomic_store_float(&engine->musical_fade_target_bits, 1.0f);
    seq_atomic_store_float(&engine->musical_fade_current_bits, 1.0f);
    atomic_store_explicit(&engine->musical_fade_snap_flag, true, memory_order_release);
    atomic_store_explicit(&engine->resampler_flush_requested, true, memory_order_release);
    seq_wake_disk_thread(engine);
    return true;
}

void seq_engine_set_preloaded_deck(SeqEngine *engine, int32_t deck_index) {
    if (!engine) return;
    if (deck_index < 0 || deck_index >= SEQ_DECK_COUNT) {
        atomic_store_explicit(&engine->preloaded_deck_index, -1, memory_order_seq_cst);
        return;
    }
    SeqDeckState ds = (SeqDeckState)atomic_load_explicit(&engine->decks[deck_index].state, memory_order_seq_cst);
    if (ds == SEQ_DECK_EMPTY || ds == SEQ_DECK_RETIRING) {
        return;
    }
    atomic_store_explicit(&engine->decks[deck_index].state, SEQ_DECK_PRELOADED, memory_order_seq_cst);
    atomic_store_explicit(&engine->preloaded_deck_index, deck_index, memory_order_seq_cst);
    seq_wake_disk_thread(engine);
}

void seq_engine_set_deck_transition_mode(SeqEngine *engine, int32_t deck_index, SeqTransitionMode mode) {
    if (!engine || deck_index < 0 || deck_index >= SEQ_DECK_COUNT) return;
    atomic_store_explicit(&engine->decks[deck_index].transition_mode, mode, memory_order_release);
}

bool seq_engine_is_deck_loaded(SeqEngine *engine, int32_t deck_index) {
    if (!engine || deck_index < 0 || deck_index >= SEQ_DECK_COUNT) return false;
    SeqDeckState ds = (SeqDeckState)atomic_load_explicit(&engine->decks[deck_index].state, memory_order_seq_cst);
    return (ds == SEQ_DECK_ACTIVE || ds == SEQ_DECK_PRELOADED);
}

static bool seq_is_deck_prefilled_internal(SeqEngine *engine, int32_t deck_index) {
    if (!engine || deck_index < 0 || deck_index >= SEQ_DECK_COUNT) return false;
    SeqDeck *deck = &engine->decks[deck_index];
    SeqDeckState ds = (SeqDeckState)atomic_load_explicit(&deck->state, memory_order_acquire);
    if (ds != SEQ_DECK_ACTIVE && ds != SEQ_DECK_PRELOADED) return false;
    uint32_t req = (uint32_t)atomic_load_explicit(&deck->requested_generation, memory_order_acquire);
    if (req == 0) return false;
    for (int b = 0; b < SEQ_BANK_COUNT; b++) {
        SeqBankState bs = (SeqBankState)atomic_load_explicit(&deck->bank_meta[b].state, memory_order_acquire);
        uint32_t bg = (uint32_t)atomic_load_explicit(&deck->bank_meta[b].generation, memory_order_acquire);
        if ((bs == SEQ_BANK_READY || bs == SEQ_BANK_ACTIVE) && bg >= req) {
            return true;
        }
    }
    return false;
}

bool seq_engine_is_deck_prefilled(SeqEngine *engine, int32_t deck_index) {
    return seq_is_deck_prefilled_internal(engine, deck_index);
}

bool seq_engine_wait_for_deck_prefill(SeqEngine *engine, int32_t deck_index, uint32_t timeout_ms) {
    if (!engine || deck_index < 0 || deck_index >= SEQ_DECK_COUNT) return false;

    pthread_mutex_lock(&engine->disk_mutex);
    pthread_cond_signal(&engine->disk_cond);

    struct timeval now;
    gettimeofday(&now, NULL);
    struct timespec deadline;
    uint64_t total_usec = (uint64_t)now.tv_usec + (uint64_t)timeout_ms * 1000ULL;
    deadline.tv_sec = now.tv_sec + (time_t)(total_usec / 1000000ULL);
    deadline.tv_nsec = (long)((total_usec % 1000000ULL) * 1000ULL);

    while (!seq_is_deck_prefilled_internal(engine, deck_index) && !engine->disk_should_exit) {
        int rc = pthread_cond_timedwait(&engine->prefill_cond, &engine->disk_mutex, &deadline);
        if (rc == ETIMEDOUT) {
            break;
        }
    }

    bool ready = seq_is_deck_prefilled_internal(engine, deck_index);
    pthread_mutex_unlock(&engine->disk_mutex);
    return ready;
}

void seq_engine_play(SeqEngine *engine) {
    if (!engine) return;

    // If stopped/paused at or past trim_end_frame (e.g., after the last song finished),
    // rewind to trim_start_frame so playback restarts cleanly instead of re-firing song end.
    int active_idx = atomic_load_explicit(&engine->active_deck_index, memory_order_seq_cst);
    if (active_idx >= 0 && active_idx < SEQ_DECK_COUNT) {
        SeqDeck *deck = &engine->decks[active_idx];
        SeqDeckState ds = (SeqDeckState)atomic_load_explicit(&deck->state, memory_order_seq_cst);
        SeqTransportState actual = (SeqTransportState)atomic_load_explicit(&engine->actual_transport, memory_order_acquire);
        if ((ds == SEQ_DECK_ACTIVE || ds == SEQ_DECK_PRELOADED)
            && (actual == SEQ_TRANSPORT_STOPPED || actual == SEQ_TRANSPORT_PAUSED)) {
            uint32_t req_gen = (uint32_t)atomic_load_explicit(&deck->requested_generation, memory_order_acquire);
            uint32_t act_gen = (uint32_t)atomic_load_explicit(&deck->active_generation, memory_order_acquire);
            int64_t pos = (req_gen > act_gen)
                ? atomic_load_explicit(&deck->seek_target_frame, memory_order_acquire)
                : atomic_load_explicit(&deck->current_frame, memory_order_acquire);
            if (pos >= deck->trim_end_frame && deck->trim_end_frame > deck->trim_start_frame) {
                atomic_store_explicit(&deck->seek_target_frame, deck->trim_start_frame, memory_order_release);
                atomic_fetch_add_explicit(&deck->requested_generation, 1u, memory_order_acq_rel);
            }
        }
    }

    atomic_store_explicit(&engine->test_tone_enabled, false, memory_order_release);
    atomic_store_explicit(&engine->immediate_stop_flag, false, memory_order_release);
    atomic_store_explicit(&engine->desired_transport, SEQ_TRANSPORT_PLAYING, memory_order_release);
    seq_wake_disk_thread(engine);
}

void seq_engine_pause(SeqEngine *engine) {
    if (!engine) return;
    atomic_store_explicit(&engine->desired_transport, SEQ_TRANSPORT_PAUSED, memory_order_release);
    seq_wake_disk_thread(engine);
}

void seq_engine_stop(SeqEngine *engine, bool immediate) {
    if (!engine) return;
    atomic_store_explicit(&engine->desired_transport, SEQ_TRANSPORT_STOPPED, memory_order_release);
    if (immediate) {
        atomic_store_explicit(&engine->test_tone_enabled, false, memory_order_release);
        atomic_store_explicit(&engine->immediate_stop_flag, true, memory_order_release);
        atomic_store_explicit(&engine->actual_transport, SEQ_TRANSPORT_STOPPED, memory_order_release);
        atomic_store_explicit(&engine->resampler_flush_requested, true, memory_order_release);
    }
    seq_wake_disk_thread(engine);
}

bool seq_engine_stop_and_wait_for_ramp(SeqEngine *engine, uint32_t timeout_ms) {
    if (!engine) return true;

    SeqTransportState actual = (SeqTransportState)atomic_load_explicit(&engine->actual_transport, memory_order_acquire);
    if (actual == SEQ_TRANSPORT_STOPPED || actual == SEQ_TRANSPORT_PAUSED) {
        // Already silent (transport_gain == 0.0f); stop cleanly without waiting.
        seq_engine_stop(engine, true);
        return true;
    }

    if (timeout_ms == 0) {
        seq_engine_stop(engine, true);
        return true;
    }

    // Request smooth 5 ms ramp-down without immediate cut.
    seq_engine_stop(engine, false);

    struct timeval now;
    gettimeofday(&now, NULL);
    uint64_t start_us = (uint64_t)now.tv_sec * 1000000ULL + (uint64_t)now.tv_usec;
    uint64_t deadline_us = start_us + (uint64_t)timeout_ms * 1000ULL;

    while (true) {
        actual = (SeqTransportState)atomic_load_explicit(&engine->actual_transport, memory_order_acquire);
        if (actual == SEQ_TRANSPORT_STOPPED) {
            return true;
        }
        gettimeofday(&now, NULL);
        uint64_t cur_us = (uint64_t)now.tv_sec * 1000000ULL + (uint64_t)now.tv_usec;
        if (cur_us >= deadline_us) {
            // Callback is not running or did not finish within deadline: force stop safely.
            seq_engine_stop(engine, true);
            return false;
        }
        usleep(500);
    }
}

void seq_engine_seek(SeqEngine *engine, int64_t target_frame) {
    if (!engine) return;
    int active_idx = atomic_load_explicit(&engine->active_deck_index, memory_order_seq_cst);
    if (active_idx < 0 || active_idx >= SEQ_DECK_COUNT) return;

    SeqDeck *deck = &engine->decks[active_idx];
    if (target_frame < deck->trim_start_frame) target_frame = deck->trim_start_frame;
    if (target_frame > deck->trim_end_frame) target_frame = deck->trim_end_frame;

    atomic_store_explicit(&deck->seek_target_frame, target_frame, memory_order_release);
    atomic_fetch_add_explicit(&deck->requested_generation, 1u, memory_order_acq_rel);
    SeqTransportState actual = (SeqTransportState)atomic_load_explicit(&engine->actual_transport, memory_order_acquire);
    if (actual == SEQ_TRANSPORT_STOPPED || actual == SEQ_TRANSPORT_PAUSED) {
        atomic_store_explicit(&engine->resampler_flush_requested, true, memory_order_release);
    }
    seq_wake_disk_thread(engine);
}

void seq_engine_set_musical_fade(SeqEngine *engine, float target_gain, double duration_seconds) {
    if (!engine) return;
    atomic_store_explicit(&engine->restore_musical_fade_when_silent, false, memory_order_release);
    float clamped_target = seq_clampf(target_gain, 0.0f, 1.0f);
    float step = 1.0f;
    if (duration_seconds > 0.0) {
        double frames = duration_seconds * (double)SEQ_SAMPLE_RATE;
        if (frames < 1.0) frames = 1.0;
        step = (float)(1.0 / frames);
    } else {
        step = (engine->ramp_frames > 0) ? (1.0f / (float)engine->ramp_frames) : 1.0f;
    }
    seq_atomic_store_float(&engine->musical_fade_step_bits, step);
    seq_atomic_store_float(&engine->musical_fade_target_bits, clamped_target);
}

void seq_engine_restore_musical_fade_after_silence(SeqEngine *engine) {
    if (!engine) return;
    SeqTransportState actual = (SeqTransportState)atomic_load_explicit(&engine->actual_transport, memory_order_acquire);
    SeqTransportState desired = (SeqTransportState)atomic_load_explicit(&engine->desired_transport, memory_order_acquire);
    if (actual == SEQ_TRANSPORT_STOPPED && desired == SEQ_TRANSPORT_STOPPED) {
        atomic_store_explicit(&engine->restore_musical_fade_when_silent, false, memory_order_release);
        seq_atomic_store_float(&engine->musical_fade_target_bits, 1.0f);
        seq_atomic_store_float(&engine->musical_fade_current_bits, 1.0f);
        atomic_store_explicit(&engine->musical_fade_snap_flag, true, memory_order_release);
        atomic_store_explicit(&engine->resampler_flush_requested, true, memory_order_release);
    } else {
        atomic_store_explicit(&engine->restore_musical_fade_when_silent, true, memory_order_release);
    }
}

void seq_engine_set_track_gain(SeqEngine *engine, int32_t deck_index, uint32_t track_index, float target_gain) {
    if (!engine || deck_index < 0 || deck_index >= SEQ_DECK_COUNT || track_index >= SEQ_MAX_TRACKS) return;
    seq_atomic_store_float(
        &engine->decks[deck_index].tracks[track_index].target_gain_bits,
        seq_clampf(target_gain, 0.0f, SEQ_MAX_TRACK_GAIN)
    );
}

void seq_engine_set_track_route(
    SeqEngine *engine,
    int32_t deck_index,
    uint32_t track_index,
    SeqRouteMode mode,
    uint8_t left_channel_zero_based,
    uint8_t right_channel_zero_based
) {
    if (!engine || deck_index < 0 || deck_index >= SEQ_DECK_COUNT || track_index >= SEQ_MAX_TRACKS) return;
    uint32_t packed = seq_pack_route(mode, left_channel_zero_based, right_channel_zero_based);
    atomic_store_explicit(&engine->decks[deck_index].tracks[track_index].packed_route, packed, memory_order_release);
}

void seq_engine_set_track_cue_signal(SeqEngine *engine, int32_t deck_index, uint32_t track_index, bool is_cue_signal) {
    if (!engine || deck_index < 0 || deck_index >= SEQ_DECK_COUNT || track_index >= SEQ_MAX_TRACKS) return;
    atomic_store_explicit(&engine->decks[deck_index].tracks[track_index].is_cue_signal, is_cue_signal, memory_order_release);
}

void seq_engine_set_master_gain(SeqEngine *engine, float target_gain) {
    if (!engine) return;
    seq_atomic_store_float(&engine->master_target_gain_bits, seq_clampf(target_gain, 0.0f, SEQ_MAX_MASTER_GAIN));
}

float seq_engine_get_master_gain(SeqEngine *engine) {
    if (!engine) return 1.0f;
    return seq_atomic_load_float(&engine->master_target_gain_bits);
}

void seq_engine_set_metering_enabled(SeqEngine *engine, bool enabled) {
    if (!engine) return;
    atomic_store_explicit(&engine->metering_enabled, enabled, memory_order_relaxed);
}

bool seq_engine_is_metering_enabled(SeqEngine *engine) {
    if (!engine) return false;
    return atomic_load_explicit(&engine->metering_enabled, memory_order_relaxed);
}

SeqMeterSnapshot seq_engine_consume_meters(SeqEngine *engine) {
    SeqMeterSnapshot snap;
    memset(&snap, 0, sizeof(snap));
    if (!engine) return snap;

    int active_idx = atomic_load_explicit(&engine->active_deck_index, memory_order_acquire);
    if (active_idx >= 0 && active_idx < SEQ_DECK_COUNT) {
        SeqDeck *deck = &engine->decks[active_idx];
        SeqDeckState ds = (SeqDeckState)atomic_load_explicit(&deck->state, memory_order_acquire);
        if (ds == SEQ_DECK_ACTIVE || ds == SEQ_DECK_PRELOADED) {
            uint32_t tc = deck->track_count;
            if (tc > SEQ_MAX_TRACKS) tc = SEQ_MAX_TRACKS;
            snap.track_count = tc;
            uint64_t clip_mask = 0;
            for (uint32_t t = 0; t < tc; t++) {
                uint32_t bits = (uint32_t)atomic_exchange_explicit(&deck->tracks[t].peak_bits, 0, memory_order_relaxed);
                snap.track_peaks[t] = seq_bits_to_float(bits);
                if (atomic_load_explicit(&deck->tracks[t].clip_latched, memory_order_relaxed)) {
                    clip_mask |= (1ULL << t);
                }
            }
            snap.track_clip_mask = clip_mask;
        }
    }

    uint32_t master_bits = (uint32_t)atomic_exchange_explicit(&engine->master_peak_bits, 0, memory_order_relaxed);
    snap.master_peak = seq_bits_to_float(master_bits);
    snap.master_clip = atomic_load_explicit(&engine->master_clip_latched, memory_order_relaxed);
    return snap;
}

void seq_engine_clear_track_clip(SeqEngine *engine, int32_t deck_index, uint32_t track_index) {
    if (!engine || deck_index < 0 || deck_index >= SEQ_DECK_COUNT || track_index >= SEQ_MAX_TRACKS) return;
    atomic_store_explicit(&engine->decks[deck_index].tracks[track_index].clip_latched, false, memory_order_relaxed);
}

void seq_engine_clear_master_clip(SeqEngine *engine) {
    if (!engine) return;
    atomic_store_explicit(&engine->master_clip_latched, false, memory_order_relaxed);
}

void seq_engine_clear_all_clips(SeqEngine *engine) {
    if (!engine) return;
    atomic_store_explicit(&engine->master_clip_latched, false, memory_order_relaxed);
    for (int d = 0; d < SEQ_DECK_COUNT; d++) {
        for (uint32_t t = 0; t < SEQ_MAX_TRACKS; t++) {
            atomic_store_explicit(&engine->decks[d].tracks[t].clip_latched, false, memory_order_relaxed);
        }
    }
}

bool seq_engine_start_test_tone(
    SeqEngine *engine,
    uint8_t channel_zero_based,
    float frequency_hz,
    float amplitude,
    uint64_t duration_frames
) {
    if (!engine) return false;

    SeqTransportState desired = (SeqTransportState)atomic_load_explicit(&engine->desired_transport, memory_order_acquire);
    SeqTransportState actual = (SeqTransportState)atomic_load_explicit(&engine->actual_transport, memory_order_acquire);
    if (desired == SEQ_TRANSPORT_PLAYING
        || actual == SEQ_TRANSPORT_PLAYING
        || actual == SEQ_TRANSPORT_PAUSING
        || actual == SEQ_TRANSPORT_STOPPING) {
        return false;
    }

    float safe_freq = seq_clampf(frequency_hz, 40.0f, 12000.0f);
    float safe_amp = seq_clampf(amplitude, 0.0f, 0.25f);
    atomic_store_explicit(&engine->immediate_stop_flag, false, memory_order_release);
    atomic_store_explicit(&engine->test_tone_channel, (uint_fast32_t)channel_zero_based, memory_order_relaxed);
    seq_atomic_store_float(&engine->test_tone_freq_bits, safe_freq);
    seq_atomic_store_float(&engine->test_tone_amp_bits, safe_amp);
    atomic_store_explicit(&engine->test_tone_remaining_frames, duration_frames, memory_order_relaxed);
    atomic_store_explicit(&engine->test_tone_enabled, true, memory_order_release);
    return true;
}

void seq_engine_stop_test_tone(SeqEngine *engine) {
    if (!engine) return;
    atomic_store_explicit(&engine->test_tone_enabled, false, memory_order_release);
    atomic_store_explicit(&engine->test_tone_remaining_frames, 0, memory_order_relaxed);
}

SeqEngineSnapshot seq_engine_get_snapshot(SeqEngine *engine) {
    SeqEngineSnapshot snap;
    memset(&snap, 0, sizeof(snap));
    snap.active_deck_index = -1;
    snap.preloaded_deck_index = -1;
    snap.musical_fade_gain = 1.0f;
    if (!engine) return snap;

    int active_idx = atomic_load_explicit(&engine->active_deck_index, memory_order_seq_cst);
    int preload_idx = atomic_load_explicit(&engine->preloaded_deck_index, memory_order_seq_cst);
    SeqTransportState actual = (SeqTransportState)atomic_load_explicit(&engine->actual_transport, memory_order_acquire);
    SeqTransportState desired = (SeqTransportState)atomic_load_explicit(&engine->desired_transport, memory_order_acquire);

    if (atomic_load_explicit(&engine->immediate_stop_flag, memory_order_acquire)) {
        actual = SEQ_TRANSPORT_STOPPED;
    }

    snap.transport_state = actual;
    snap.active_deck_index = active_idx;
    snap.preloaded_deck_index = preload_idx;

    if (active_idx >= 0 && active_idx < SEQ_DECK_COUNT) {
        SeqDeck *deck = &engine->decks[active_idx];
        snap.trim_start_frame = deck->trim_start_frame;
        snap.trim_end_frame = deck->trim_end_frame;

        uint32_t req_gen = (uint32_t)atomic_load_explicit(&deck->requested_generation, memory_order_acquire);
        uint32_t act_gen = (uint32_t)atomic_load_explicit(&deck->active_generation, memory_order_acquire);
        if ((actual == SEQ_TRANSPORT_STOPPED || actual == SEQ_TRANSPORT_PAUSED) && req_gen > act_gen) {
            snap.current_frame = atomic_load_explicit(&deck->seek_target_frame, memory_order_acquire);
        } else {
            snap.current_frame = atomic_load_explicit(&deck->current_frame, memory_order_acquire);
        }
    }

    float mf_current = seq_atomic_load_float(&engine->musical_fade_current_bits);
    float mf_target = seq_atomic_load_float(&engine->musical_fade_target_bits);
    snap.musical_fade_gain = mf_current;
    snap.is_musical_fade_active = (mf_target < 0.999f || mf_current < 0.999f);
    snap.is_test_tone_active = atomic_load_explicit(&engine->test_tone_enabled, memory_order_acquire)
        && desired != SEQ_TRANSPORT_PLAYING
        && actual != SEQ_TRANSPORT_PLAYING;
    snap.song_finished_count = (uint64_t)atomic_load_explicit(&engine->song_finished_count, memory_order_acquire);
    snap.auto_advanced_count = (uint64_t)atomic_load_explicit(&engine->auto_advanced_count, memory_order_acquire);
    return snap;
}

SeqDiagnostics seq_engine_get_diagnostics(SeqEngine *engine) {
    SeqDiagnostics diag;
    memset(&diag, 0, sizeof(diag));
    diag.last_disk_read_error_deck = -1;
    diag.last_disk_read_error_track_index = -1;
    diag.last_disk_read_error_reason = SEQ_READ_ERROR_NONE;
    if (!engine) return diag;

    diag.underrun_count = (uint64_t)atomic_load_explicit(&engine->underrun_count, memory_order_relaxed);
    diag.underrun_frames = (uint64_t)atomic_load_explicit(&engine->underrun_frames, memory_order_relaxed);
    diag.total_callbacks = (uint64_t)atomic_load_explicit(&engine->total_callbacks, memory_order_relaxed);
    diag.total_frames_rendered = (uint64_t)atomic_load_explicit(&engine->total_frames_rendered, memory_order_relaxed);
    diag.min_buffer_fill_frames = (uint32_t)atomic_load_explicit(&engine->min_buffer_fill_frames, memory_order_relaxed);
    diag.buffer_capacity_frames = engine->ring_buffer_frames;
    diag.last_callback_duration_us = (double)atomic_load_explicit(&engine->last_callback_ns, memory_order_relaxed) / 1000.0;
    diag.max_callback_duration_us = (double)atomic_load_explicit(&engine->max_callback_ns, memory_order_relaxed) / 1000.0;

    // Acquire load on disk_read_error_count synchronizes with release store in disk reader thread.
    diag.disk_read_error_count = (uint64_t)atomic_load_explicit(&engine->disk_read_error_count, memory_order_acquire);
    diag.last_disk_read_error_deck = atomic_load_explicit(&engine->last_disk_read_error_deck, memory_order_relaxed);
    diag.last_disk_read_error_track_index = atomic_load_explicit(&engine->last_disk_read_error_track_index, memory_order_relaxed);
    diag.last_disk_read_error_reason = (SeqDiskReadErrorReason)atomic_load_explicit(&engine->last_disk_read_error_reason, memory_order_relaxed);
    diag.last_disk_read_error_errno = atomic_load_explicit(&engine->last_disk_read_error_errno, memory_order_relaxed);
    for (int d = 0; d < SEQ_DECK_COUNT; d++) {
        diag.deck_read_error_track_mask[d] = (uint64_t)atomic_load_explicit(&engine->decks[d].read_error_track_mask, memory_order_acquire);
    }
    return diag;
}

void seq_engine_reset_diagnostics(SeqEngine *engine) {
    if (!engine) return;
    atomic_store_explicit(&engine->underrun_count, 0, memory_order_relaxed);
    atomic_store_explicit(&engine->underrun_frames, 0, memory_order_relaxed);
    atomic_store_explicit(&engine->total_callbacks, 0, memory_order_relaxed);
    atomic_store_explicit(&engine->total_frames_rendered, 0, memory_order_relaxed);
    atomic_store_explicit(&engine->min_buffer_fill_frames, engine->ring_buffer_frames, memory_order_relaxed);
    atomic_store_explicit(&engine->last_callback_ns, 0, memory_order_relaxed);
    atomic_store_explicit(&engine->max_callback_ns, 0, memory_order_relaxed);

    atomic_store_explicit(&engine->disk_read_error_count, 0, memory_order_release);
    atomic_store_explicit(&engine->last_disk_read_error_deck, -1, memory_order_relaxed);
    atomic_store_explicit(&engine->last_disk_read_error_track_index, -1, memory_order_relaxed);
    atomic_store_explicit(&engine->last_disk_read_error_reason, SEQ_READ_ERROR_NONE, memory_order_relaxed);
    atomic_store_explicit(&engine->last_disk_read_error_errno, 0, memory_order_relaxed);
    for (int d = 0; d < SEQ_DECK_COUNT; d++) {
        atomic_store_explicit(&engine->decks[d].read_error_track_mask, 0, memory_order_release);
        for (uint32_t t = 0; t < SEQ_MAX_TRACKS; t++) {
            atomic_store_explicit(&engine->decks[d].tracks[t].read_error_reason, SEQ_READ_ERROR_NONE, memory_order_relaxed);
            atomic_store_explicit(&engine->decks[d].tracks[t].read_error_errno, 0, memory_order_relaxed);
        }
    }
}

void seq_engine_get_track_read_error(
    SeqEngine *engine,
    int32_t deck_index,
    uint32_t track_index,
    SeqDiskReadErrorReason *out_reason,
    int32_t *out_errno
) {
    if (out_reason) *out_reason = SEQ_READ_ERROR_NONE;
    if (out_errno) *out_errno = 0;
    if (!engine || deck_index < 0 || deck_index >= SEQ_DECK_COUNT || track_index >= SEQ_MAX_TRACKS) {
        return;
    }
    SeqTrackSlot *track = &engine->decks[deck_index].tracks[track_index];
    if (out_reason) {
        *out_reason = (SeqDiskReadErrorReason)atomic_load_explicit(&track->read_error_reason, memory_order_acquire);
    }
    if (out_errno) {
        *out_errno = atomic_load_explicit(&track->read_error_errno, memory_order_acquire);
    }
}

int64_t seq_engine_get_track_timeline_frame(SeqEngine *engine, int32_t deck_index, uint32_t track_index) {
    if (!engine || deck_index < 0 || deck_index >= SEQ_DECK_COUNT) return -1;
    SeqDeck *deck = &engine->decks[deck_index];
    if (track_index >= deck->track_count) return -1;
    int bank_idx = atomic_load_explicit(&deck->active_bank, memory_order_acquire);
    if (bank_idx < 0 || bank_idx >= SEQ_BANK_COUNT) return -1;
    int64_t start_frame = atomic_load_explicit(&deck->bank_meta[bank_idx].start_frame, memory_order_acquire);
    uint64_t r = atomic_load_explicit(&deck->tracks[track_index].banks[bank_idx].read_pos, memory_order_acquire);
    return start_frame + (int64_t)r;
}

void seq_engine_set_quiescence_timeout_ms(SeqEngine *engine, uint32_t timeout_ms) {
    if (!engine) return;
    atomic_store_explicit(
        &engine->quiescence_timeout_ms,
        timeout_ms > 0 ? timeout_ms : SEQ_DEFAULT_QUIESCENCE_TIMEOUT_MS,
        memory_order_relaxed
    );
}

bool seq_engine_deck_has_allocated_buffers(SeqEngine *engine, int32_t deck_index) {
    if (!engine || deck_index < 0 || deck_index >= SEQ_DECK_COUNT) return false;
    pthread_mutex_lock(&engine->disk_mutex);
    SeqDeck *deck = &engine->decks[deck_index];
    bool has_buffers = false;
    for (uint32_t t = 0; t < SEQ_MAX_TRACKS; t++) {
        for (int b = 0; b < SEQ_BANK_COUNT; b++) {
            if (deck->tracks[t].banks[b].buffer != NULL) {
                has_buffers = true;
                break;
            }
        }
        if (has_buffers) break;
    }
    pthread_mutex_unlock(&engine->disk_mutex);
    return has_buffers;
}

void seq_engine_debug_enter_render_epoch(SeqEngine *engine) {
    if (!engine) return;
    atomic_fetch_add_explicit(&engine->render_epoch, 1u, memory_order_seq_cst);
}

void seq_engine_debug_exit_render_epoch(SeqEngine *engine) {
    if (!engine) return;
    atomic_fetch_add_explicit(&engine->render_epoch, 1u, memory_order_seq_cst);
}
