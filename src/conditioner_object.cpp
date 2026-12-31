#include "conditioner_object.h"

#include <algorithm>
#include <cmath>
#include <limits>

#include <godot_cpp/core/class_db.hpp>

using namespace godot;

static float mono_sample(Vector2 sample) {
    return (sample.x + sample.y) * 0.5F;
}

void TwoVoipConditioner::_bind_methods() {
    BIND_ENUM_CONSTANT(DENOISING_DISABLED);
    BIND_ENUM_CONSTANT(DENOISING_LOW);
    BIND_ENUM_CONSTANT(DENOISING_MODERATE);
    BIND_ENUM_CONSTANT(DENOISING_HIGH);
    BIND_ENUM_CONSTANT(DENOISING_VERY_HIGH);

    ClassDB::bind_method(D_METHOD("initialize", "chunk_ms", "input_sample_rate", "output_sample_rate", "channels"), &TwoVoipConditioner::initialize);
    ClassDB::bind_method(D_METHOD("has_voice_processing"), &TwoVoipConditioner::has_voice_processing);
    ClassDB::bind_method(D_METHOD("get_input_chunk_size"), &TwoVoipConditioner::get_input_chunk_size);
    ClassDB::bind_method(D_METHOD("get_output_chunk_size"), &TwoVoipConditioner::get_output_chunk_size);
    ClassDB::bind_method(D_METHOD("condition", "microphone_frames", "render_frames"), &TwoVoipConditioner::condition);
    ClassDB::bind_method(D_METHOD("get_peak"), &TwoVoipConditioner::get_peak);
    ClassDB::bind_method(D_METHOD("get_rms"), &TwoVoipConditioner::get_rms);
    ClassDB::bind_method(D_METHOD("reset"), &TwoVoipConditioner::reset);
    ClassDB::bind_method(D_METHOD("set_echo_cancel_enabled", "enabled"), &TwoVoipConditioner::set_echo_cancel_enabled);
    ClassDB::bind_method(D_METHOD("set_denoising_level", "level"), &TwoVoipConditioner::set_denoising_level);
    ClassDB::bind_method(D_METHOD("set_agc_enabled", "enabled"), &TwoVoipConditioner::set_agc_enabled);
    ClassDB::bind_method(D_METHOD("set_stream_delay_ms", "delay_ms"), &TwoVoipConditioner::set_stream_delay_ms);
    ClassDB::bind_method(D_METHOD("get_stream_delay_ms"), &TwoVoipConditioner::get_stream_delay_ms);
    ClassDB::bind_method(D_METHOD("get_echo_return_loss_db"), &TwoVoipConditioner::get_echo_return_loss_db);
    ClassDB::bind_method(D_METHOD("get_echo_return_loss_enhancement_db"), &TwoVoipConditioner::get_echo_return_loss_enhancement_db);
}

Error TwoVoipConditioner::initialize(int chunk_ms, int input_rate, int output_rate, int channels) {
    if (resampler) {
        speex_resampler_destroy(resampler);
        resampler = nullptr;
    }
    clear_voice();
    input_chunk_size = output_chunk_size = 0;
    last_peak = last_rms = 0.0F;
    if (chunk_ms <= 0 || input_rate <= 0 || output_rate <= 0 || (channels != 1 && channels != 2) ||
            std::max(input_rate, output_rate) > std::numeric_limits<int>::max() / chunk_ms ||
            input_rate * chunk_ms % 1000 || output_rate * chunk_ms % 1000)
        return ERR_INVALID_PARAMETER;

    if (channels == 1) {
        Error error = initialize_voice(chunk_ms, input_rate, output_rate);
        if (error != OK)
            return error;
    }
    if (!has_voice_processing() && input_rate != output_rate) {
        int error;
        resampler = speex_resampler_init(1, input_rate, output_rate, SPEEX_RESAMPLER_QUALITY_DEFAULT, &error);
        if (!resampler || error != RESAMPLER_ERR_SUCCESS) {
            if (resampler)
                speex_resampler_destroy(resampler);
            resampler = nullptr;
            return ERR_CANT_CREATE;
        }
    }

    input_chunk_size = input_rate * chunk_ms / 1000;
    output_chunk_size = output_rate * chunk_ms / 1000;
    mono_input.resize(input_chunk_size);
    return OK;
}

PackedFloat32Array TwoVoipConditioner::condition(const PackedVector2Array &microphone, const PackedVector2Array &render) {
    last_peak = last_rms = 0.0F;
    ERR_FAIL_COND_V_MSG(input_chunk_size == 0 || microphone.size() != input_chunk_size, PackedFloat32Array(),
            "TwoVoipConditioner requires one full microphone chunk.");
    for (int frame = 0; frame < input_chunk_size; frame++)
        mono_input[frame] = mono_sample(microphone[frame]);

    PackedFloat32Array output;
    output.resize(output_chunk_size);
    float *samples = output.ptrw();
    if (has_voice_processing()) {
        if (!process_voice(render, samples))
            return {};
    } else if (resampler) {
        spx_uint32_t in = input_chunk_size, out = output_chunk_size;
        int error = speex_resampler_process_float(resampler, 0, mono_input.data(), &in, samples, &out);
        ERR_FAIL_COND_V_MSG(error != RESAMPLER_ERR_SUCCESS || in != unsigned(input_chunk_size) || out != unsigned(output_chunk_size),
                PackedFloat32Array(), "TwoVoipConditioner could not resample a full chunk.");
    } else {
        std::copy(mono_input.begin(), mono_input.end(), samples);
    }

    double sum_squares = 0.0;
    for (int frame = 0; frame < output_chunk_size; frame++) {
        const float sample = samples[frame];
        last_peak = std::max(last_peak, std::abs(sample));
        sum_squares += double(sample) * sample;
    }
    last_rms = std::sqrt(sum_squares / output_chunk_size);
    return output;
}

void TwoVoipConditioner::reset() {
    reset_voice();
    if (resampler)
        speex_resampler_reset_mem(resampler);
    last_peak = last_rms = 0.0F;
}

TwoVoipConditioner::~TwoVoipConditioner() {
    if (resampler)
        speex_resampler_destroy(resampler);
}

#ifdef WEBRTC_APM

bool TwoVoipConditioner::has_voice_processing() const { return processor != nullptr; }

void TwoVoipConditioner::clear_voice() { processor = nullptr; }

Error TwoVoipConditioner::initialize_voice(int chunk_ms, int input_rate, int output_rate) {
    if (chunk_ms % 10 || input_rate < 8000 || input_rate > 384000 || input_rate % 100 ||
            output_rate < 8000 || output_rate > 384000 || output_rate % 100)
        return ERR_INVALID_PARAMETER;
    config.echo_canceller.enforce_high_pass_filtering = false;
    processor = webrtc::AudioProcessingBuilder().SetConfig(config).Create();
    if (!processor || processor->Initialize() != webrtc::AudioProcessing::kNoError) {
        processor = nullptr;
        return ERR_CANT_CREATE;
    }
    input_config = webrtc::StreamConfig(input_rate, 1);
    output_config = webrtc::StreamConfig(output_rate, 1);
    render_mono.assign(input_rate * chunk_ms / 1000, 0.0F);
    return OK;
}

void TwoVoipConditioner::reset_voice() {
    if (processor) {
        processor->Initialize();
        std::fill(render_mono.begin(), render_mono.end(), 0.0F);
    }
}

bool TwoVoipConditioner::process_voice(const PackedVector2Array &render, float *output) {
    const bool echo_enabled = config.echo_canceller.enabled;
    if (echo_enabled) {
        ERR_FAIL_COND_V_MSG(render.size() > input_chunk_size, false, "TwoVoipConditioner received too many render frames.");
        // Keep the tail of the previous reference when Master capture is short.
        int retained = input_chunk_size - render.size();
        for (int frame = 0; frame < retained; frame++)
            render_mono[frame] = render_mono[render.size() + frame];
        for (int frame = 0; frame < render.size(); frame++)
            render_mono[retained + frame] = mono_sample(render[frame]);
    }
    int input_block = input_config.num_frames();
    int output_block = output_config.num_frames();
    for (int in = 0, out = 0; in < input_chunk_size; in += input_block, out += output_block) {
        const float *reference[] = { render_mono.data() + in };
        if (echo_enabled && processor->AnalyzeReverseStream(reference, input_config) != webrtc::AudioProcessing::kNoError)
            return false;
        const float *capture[] = { mono_input.data() + in };
        float *conditioned[] = { output + out };
        if (processor->ProcessStream(capture, input_config, output_config, conditioned) != webrtc::AudioProcessing::kNoError)
            return false;
    }
    return true;
}

void TwoVoipConditioner::set_echo_cancel_enabled(bool enabled) {
    if (!processor && input_chunk_size)
        return;
    config.echo_canceller.enabled = enabled;
    if (!enabled)
        std::fill(render_mono.begin(), render_mono.end(), 0.0F);
    if (processor)
        processor->ApplyConfig(config);
}

void TwoVoipConditioner::set_denoising_level(DenoisingLevel level) {
    if (!processor && input_chunk_size)
        return;
    ERR_FAIL_COND(level < DENOISING_DISABLED || level > DENOISING_VERY_HIGH);
    using NoiseSuppression = webrtc::AudioProcessing::Config::NoiseSuppression;
    const NoiseSuppression::Level levels[] = {
        NoiseSuppression::kLow, NoiseSuppression::kModerate, NoiseSuppression::kHigh, NoiseSuppression::kVeryHigh
    };
    config.noise_suppression.enabled = level != DENOISING_DISABLED;
    if (level != DENOISING_DISABLED)
        config.noise_suppression.level = levels[level - 1];
    if (processor)
        processor->ApplyConfig(config);
}

void TwoVoipConditioner::set_agc_enabled(bool enabled) {
    if (!processor && input_chunk_size)
        return;
    config.gain_controller2.enabled = enabled;
    config.gain_controller2.input_volume_controller.enabled = false;
    config.gain_controller2.adaptive_digital.enabled = enabled;
    if (processor)
        processor->ApplyConfig(config);
}

void TwoVoipConditioner::set_stream_delay_ms(int delay_ms) {
    if (processor)
        processor->set_stream_delay_ms(delay_ms);
}

int TwoVoipConditioner::get_stream_delay_ms() const {
    if (processor)
        return processor->GetStatistics().delay_ms.value_or(-1);
    return -1;
}

double TwoVoipConditioner::get_echo_return_loss_db() const {
    if (processor)
        return processor->GetStatistics().echo_return_loss.value_or(NAN);
    return NAN;
}

double TwoVoipConditioner::get_echo_return_loss_enhancement_db() const {
    if (processor)
        return processor->GetStatistics().echo_return_loss_enhancement.value_or(NAN);
    return NAN;
}

#else

bool TwoVoipConditioner::has_voice_processing() const { return false; }
void TwoVoipConditioner::clear_voice() {}
Error TwoVoipConditioner::initialize_voice(int, int, int) { return OK; }
void TwoVoipConditioner::reset_voice() {}
bool TwoVoipConditioner::process_voice(const PackedVector2Array &, float *) { return false; }

void TwoVoipConditioner::set_echo_cancel_enabled(bool) {}
void TwoVoipConditioner::set_denoising_level(DenoisingLevel) {}
void TwoVoipConditioner::set_agc_enabled(bool) {}
void TwoVoipConditioner::set_stream_delay_ms(int) {}
int TwoVoipConditioner::get_stream_delay_ms() const { return -1; }
double TwoVoipConditioner::get_echo_return_loss_db() const { return NAN; }
double TwoVoipConditioner::get_echo_return_loss_enhancement_db() const { return NAN; }

#endif
