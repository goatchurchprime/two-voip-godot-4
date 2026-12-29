#pragma once

#include <atomic>
#include <cstdint>
#include <godot_cpp/classes/audio_effect.hpp>
#include <godot_cpp/classes/audio_effect_instance.hpp>
#include <godot_cpp/classes/audio_frame.hpp>

namespace godot {

// One atomic snapshot per Opus packet. These bits never leave this process.
// The serialized properties below are ordinary Godot integers and booleans.
struct CodecSettings {
    uint64_t bitrate : 19;
    uint64_t application : 2;
    uint64_t signal_type : 2;
    uint64_t complexity : 4;
    uint64_t frame_duration : 3;
    uint64_t channels : 2;
    uint64_t rate_control : 2;
    uint64_t bandwidth : 3;
    uint64_t dtx : 1;
    uint64_t inband_fec : 1;
    uint64_t packet_loss_percent : 7;
    uint64_t latency_matched_bypass : 1;
    uint64_t opus_sample_rate : 16;
    uint64_t reserved : 1;
};
static_assert(sizeof(CodecSettings) == 8);
static_assert(std::atomic<CodecSettings>::is_always_lock_free);

class AudioEffectOpusCodec : public AudioEffect {
    GDCLASS(AudioEffectOpusCodec, AudioEffect)
    friend class AudioEffectOpusCodecInstance;
    std::atomic<CodecSettings> settings{CodecSettings{
        24000, 0, 0, 10, 3, 2, 0, 0, false, false, 0, false, 48000, 0}};

protected:
    static void _bind_methods();

public:
    Ref<AudioEffectInstance> _instantiate() override;

#define CODEC_PROPERTY(type, name, valid) \
    type get_##name() const { return settings.load().name; } \
    void set_##name(type value) { \
        ERR_FAIL_COND(!(valid)); \
        auto old = settings.load(); \
        CodecSettings next; \
        do { \
            next = old; \
            next.name = value; \
        } while (!settings.compare_exchange_weak(old, next)); \
    }
    CODEC_PROPERTY(int, bitrate, value >= 500 && value <= 512000)
    CODEC_PROPERTY(int, application, value >= 0 && value <= 2)
    CODEC_PROPERTY(int, signal_type, value >= 0 && value <= 2)
    CODEC_PROPERTY(int, complexity, value >= 0 && value <= 10)
    CODEC_PROPERTY(int, frame_duration, value >= 0 && value <= 5)
    CODEC_PROPERTY(int, channels, value == 1 || value == 2)
    CODEC_PROPERTY(int, rate_control, value >= 0 && value <= 2)
    CODEC_PROPERTY(int, bandwidth, value >= 0 && value <= 5)
    CODEC_PROPERTY(bool, dtx, true)
    CODEC_PROPERTY(bool, inband_fec, true)
    CODEC_PROPERTY(int, packet_loss_percent, value >= 0 && value <= 100)
    CODEC_PROPERTY(bool, latency_matched_bypass, true)
    CODEC_PROPERTY(int, opus_sample_rate, value == 8000 || value == 12000 ||
            value == 16000 || value == 24000 || value == 48000)
#undef CODEC_PROPERTY
};

class AudioEffectOpusCodecInstance : public AudioEffectInstance {
    GDCLASS(AudioEffectOpusCodecInstance, AudioEffectInstance)
    friend class AudioEffectOpusCodec;
    Ref<AudioEffectOpusCodec> effect;
    struct Processor;
    Processor *processor = nullptr;

protected:
    static void _bind_methods();

public:
    ~AudioEffectOpusCodecInstance() override;
    // Last applied delay in mix-rate frames, or -1 before configuration.
    int get_delay_frames() const;
    void _process(const void *src, AudioFrame *dst, int32_t count) override;
    bool _process_silence() const override { return true; }
};

} // namespace godot
