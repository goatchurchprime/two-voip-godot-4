#ifndef CONDITIONER_OBJECT_H
#define CONDITIONER_OBJECT_H

#include <vector>
#include <godot_cpp/variant/packed_float32_array.hpp>

#include <godot_cpp/classes/ref_counted.hpp>
#include <godot_cpp/variant/packed_vector2_array.hpp>

#include "speex/speex_resampler.h"
#ifdef WEBRTC_APM
#include "api/audio/audio_processing.h"
#endif

namespace godot {

class TwoVoipConditioner : public RefCounted {
    GDCLASS(TwoVoipConditioner, RefCounted)

    SpeexResamplerState *resampler = nullptr;
    int input_chunk_size = 0;
    int output_chunk_size = 0;
    float last_peak = 0.0F;
    float last_rms = 0.0F;
    std::vector<float> mono_input;

#ifdef WEBRTC_APM
    rtc::scoped_refptr<webrtc::AudioProcessing> processor;
    webrtc::AudioProcessing::Config config;
    webrtc::StreamConfig input_config, output_config;
    std::vector<float> render_mono;
#endif

    void clear_voice();
    Error initialize_voice(int chunk_ms, int input_rate, int output_rate);
    bool process_voice(const PackedVector2Array &render_frames, float *output);
    void reset_voice();

protected:
    static void _bind_methods();

public:
    enum DenoisingLevel {
        DENOISING_DISABLED,
        DENOISING_LOW,
        DENOISING_MODERATE,
        DENOISING_HIGH,
        DENOISING_VERY_HIGH,
    };

    Error initialize(int p_chunk_ms, int p_input_sample_rate, int p_output_sample_rate, int p_channels);
    bool has_voice_processing() const;
    int get_input_chunk_size() const { return input_chunk_size; }
    int get_output_chunk_size() const { return output_chunk_size; }
    PackedFloat32Array condition(const PackedVector2Array &p_microphone_frames,
            const PackedVector2Array &p_render_frames);
    float get_peak() const { return last_peak; }
    float get_rms() const { return last_rms; }
    void set_echo_cancel_enabled(bool enabled);
    void set_denoising_level(DenoisingLevel level);
    void set_agc_enabled(bool enabled);
    void set_stream_delay_ms(int delay_ms);
    int get_stream_delay_ms() const;
    double get_echo_return_loss_db() const;
    double get_echo_return_loss_enhancement_db() const;
    void reset();

    ~TwoVoipConditioner();
};

} // namespace godot

VARIANT_ENUM_CAST(godot::TwoVoipConditioner::DenoisingLevel);

#endif
