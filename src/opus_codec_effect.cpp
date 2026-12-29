#include "opus_codec_effect.h"
#include <godot_cpp/classes/audio_server.hpp>
#include <algorithm>
#include <cmath>
#include <cstring>
#include <vector>
#include "opus.h"
#include "speex/speex_resampler.h"

namespace godot {

void AudioEffectOpusCodec::_bind_methods() {
#define BIND_CODEC(name, type, hint, choices) \
    ClassDB::bind_method(D_METHOD("set_" #name, "value"), &AudioEffectOpusCodec::set_##name); \
    ClassDB::bind_method(D_METHOD("get_" #name), &AudioEffectOpusCodec::get_##name); \
    ADD_PROPERTY(PropertyInfo(Variant::type, #name, PROPERTY_HINT_##hint, choices), "set_" #name, "get_" #name)
    BIND_CODEC(bitrate, INT, RANGE, "500,512000,1,suffix:bps");
    BIND_CODEC(application, INT, ENUM, "VoIP,Audio,Restricted Low Delay");
    BIND_CODEC(signal_type, INT, ENUM, "Auto,Voice,Music");
    BIND_CODEC(complexity, INT, RANGE, "0,10,1");
    BIND_CODEC(frame_duration, INT, ENUM, "2.5 ms,5 ms,10 ms,20 ms,40 ms,60 ms");
    BIND_CODEC(channels, INT, ENUM, "Mono:1,Stereo:2");
    BIND_CODEC(opus_sample_rate, INT, ENUM, "8 kHz:8000,12 kHz:12000,16 kHz:16000,24 kHz:24000,48 kHz:48000");
    BIND_CODEC(rate_control, INT, ENUM, "VBR,Constrained VBR,CBR");
    BIND_CODEC(bandwidth, INT, ENUM, "Auto,Narrow,Medium,Wide,Superwide,Full");
    BIND_CODEC(dtx, BOOL, NONE, "");
    BIND_CODEC(inband_fec, BOOL, NONE, "");
    BIND_CODEC(packet_loss_percent, INT, RANGE, "0,100,1,suffix:%");
    BIND_CODEC(latency_matched_bypass, BOOL, NONE, "");
#undef BIND_CODEC
}

void AudioEffectOpusCodecInstance::_bind_methods() {
    ClassDB::bind_method(D_METHOD("get_delay_frames"), &AudioEffectOpusCodecInstance::get_delay_frames);
}

struct AudioEffectOpusCodecInstance::Processor {
    // Keep both directions streaming. At 44.1 kHz, a 2.5 ms packet spans
    // 110.25 frames: rounding every packet independently would drift.
    struct RatePair {
        SpeexResamplerState *pre = nullptr;
        SpeexResamplerState *post = nullptr;
        ~RatePair() {
            if (pre) speex_resampler_destroy(pre);
            if (post) speex_resampler_destroy(post);
        }
    };
    static constexpr int rates[] = {8000, 12000, 16000, 24000, 48000};
    RatePair pairs[5];
    RatePair *pair = nullptr;
    const int mix_rate;
    OpusEncoder *encoder;
    OpusDecoder *decoder;
    CodecSettings active{};
    int packet_frames = 0;
    int filled = 0;
    int delay = 0;
    std::atomic<int> published_delay{ -1 };
    float bypass = 0;
    float input[2880 * 2]; // 60 ms at 48 kHz, stereo
    float decoded[2880 * 2];
    unsigned char packet[4096];
    std::vector<float> converted;
    std::vector<AudioFrame> dry, wet;
    int read = 0, write = 0;
    bool ready = false;

    explicit Processor(int rate) : mix_rate(rate), converted(2 * (rate / 10 + 2)),
            dry(rate / 5), wet(rate / 5) {
        // Stereo allocations also hold mono states. Re-init in place on structural edits.
        encoder = opus_encoder_create(48000, 2, OPUS_APPLICATION_VOIP, nullptr);
        decoder = opus_decoder_create(48000, 2, nullptr);
        if (!encoder || !decoder) return;
        for (int i = 0; i < 5; ++i) {
            if (rate == rates[i]) continue;
            pairs[i].pre = speex_resampler_init(2, rate, rates[i], SPEEX_RESAMPLER_QUALITY_DEFAULT, nullptr);
            pairs[i].post = speex_resampler_init(2, rates[i], rate, SPEEX_RESAMPLER_QUALITY_DEFAULT, nullptr);
            if (!pairs[i].pre || !pairs[i].post) return;
        }
        ready = true;
    }

    ~Processor() {
        if (encoder) opus_encoder_destroy(encoder);
        if (decoder) opus_decoder_destroy(decoder);
    }

    // Drain both channels before resetting the fractional clock. This also
    // clears the second channel's history when switching back to a used rate.
    void reset_filter(SpeexResamplerState *state) {
        spx_uint32_t silence = 2 * speex_resampler_get_input_latency(state);
        spx_uint32_t capacity = converted.size() / 2;
        speex_resampler_process_interleaved_float(state, nullptr, &silence, converted.data(), &capacity);
        speex_resampler_reset_mem(state);
    }

    bool configure(CodecSettings s) {
        if (std::memcmp(&s, &active, sizeof(s)) == 0) return true;
        const int rate = s.opus_sample_rate;
        if (rate != active.opus_sample_rate || s.application != active.application ||
                s.channels != active.channels || s.frame_duration != active.frame_duration) {
            const int applications[] = {OPUS_APPLICATION_VOIP, OPUS_APPLICATION_AUDIO, OPUS_APPLICATION_RESTRICTED_LOWDELAY};
            const int units[] = {1, 2, 4, 8, 16, 24}; // in 2.5 ms units
            packet_frames = rate / 400 * units[s.frame_duration];
            if (opus_encoder_init(encoder, rate, s.channels, applications[s.application]) != OPUS_OK ||
                    opus_decoder_init(decoder, rate, s.channels) != OPUS_OK) return false;

            // One packet of FIFO delay, plus codec and filter group delays on the dry path.
            const int initial = (packet_frames * mix_rate + rate - 1) / rate;
            int lookahead = 0;
            if (opus_encoder_ctl(encoder, OPUS_GET_LOOKAHEAD(&lookahead)) != OPUS_OK) return false;
            pair = nullptr;
            int pre_delay = 0;
            if (rate != mix_rate) {
                pair = &pairs[std::find(rates, rates + 5, rate) - rates];
                reset_filter(pair->pre);
                reset_filter(pair->post);
                pre_delay = speex_resampler_get_input_latency(pair->pre);
                lookahead += speex_resampler_get_input_latency(pair->post);
            }
            delay = initial + pre_delay + int(std::lround(double(lookahead) * mix_rate / rate));
            std::fill(wet.begin(), wet.end(), AudioFrame{});
            write = (read + initial) % wet.size();
            if (!active.opus_sample_rate) bypass = s.latency_matched_bypass;
        }

        const int signals[] = {OPUS_AUTO, OPUS_SIGNAL_VOICE, OPUS_SIGNAL_MUSIC};
        const int bands[] = {OPUS_AUTO, OPUS_BANDWIDTH_NARROWBAND, OPUS_BANDWIDTH_MEDIUMBAND,
                OPUS_BANDWIDTH_WIDEBAND, OPUS_BANDWIDTH_SUPERWIDEBAND, OPUS_BANDWIDTH_FULLBAND};
        if (opus_encoder_ctl(encoder, OPUS_SET_BITRATE(int(s.bitrate))) ||
                opus_encoder_ctl(encoder, OPUS_SET_COMPLEXITY(int(s.complexity))) ||
                opus_encoder_ctl(encoder, OPUS_SET_SIGNAL(signals[s.signal_type])) ||
                opus_encoder_ctl(encoder, OPUS_SET_BANDWIDTH(bands[s.bandwidth])) ||
                opus_encoder_ctl(encoder, OPUS_SET_VBR(s.rate_control != 2 ? 1 : 0)) ||
                opus_encoder_ctl(encoder, OPUS_SET_VBR_CONSTRAINT(s.rate_control == 1 ? 1 : 0)) ||
                opus_encoder_ctl(encoder, OPUS_SET_DTX(int(s.dtx))) ||
                opus_encoder_ctl(encoder, OPUS_SET_INBAND_FEC(int(s.inband_fec))) ||
                opus_encoder_ctl(encoder, OPUS_SET_PACKET_LOSS_PERC(int(s.packet_loss_percent)))) return false;
        active = s;
        published_delay.store(delay, std::memory_order_relaxed);
        return true;
    }

    bool round_trip() {
        if (active.channels == 1) {
            for (int i = 0; i < packet_frames; ++i) input[i] = (input[2*i] + input[2*i+1]) * 0.5f;
        }
        int bytes = opus_encode_float(encoder, input, packet_frames, packet, sizeof(packet));
        if (bytes < 0 || opus_decode_float(decoder, packet, bytes, decoded, packet_frames, 0) != packet_frames)
            return false;
        if (active.channels == 1) {
            for (int i = packet_frames - 1; i >= 0; --i) decoded[2*i+1] = decoded[2*i] = decoded[i];
        }
        const float *output = decoded;
        spx_uint32_t n = packet_frames;
        if (pair) {
            spx_uint32_t used = packet_frames;
            n = converted.size() / 2;
            if (speex_resampler_process_interleaved_float(pair->post, decoded, &used, converted.data(), &n) ||
                    used != unsigned(packet_frames)) return false;
            output = converted.data();
        }
        for (unsigned i = 0; i < n; ++i) {
            wet[write] = {output[2*i], output[2*i+1]};
            if (++write == int(wet.size())) write = 0;
        }
        return true;
    }

    void process(const std::atomic<CodecSettings> &settings, const AudioFrame *src, AudioFrame *dst, int count) {
        while (count > 0 && ready) {
            if (!filled && !configure(settings.load())) { ready = false; break; }
            float stereo[512];
            spx_uint32_t used = std::min(count, 256);
            for (unsigned i = 0; i < used; ++i) {
                stereo[2*i] = src[i].left;
                stereo[2*i+1] = src[i].right;
            }
            spx_uint32_t produced = packet_frames - filled;
            if (pair) {
                if (speex_resampler_process_interleaved_float(pair->pre, stereo, &used,
                        input + 2*filled, &produced) || (!used && !produced)) { ready = false; break; }
            } else {
                used = produced = std::min(used, produced);
                std::copy_n(stereo, 2*used, input + 2*filled);
            }
            filled += produced;
            if (filled == packet_frames) {
                if (!round_trip()) { ready = false; break; }
                filled = 0;
            }
            // Crossfade for 5 ms without stopping the codec or changing the timeline.
            const float step = 200.0f / mix_rate;
            for (unsigned i = 0; i < used; ++i) {
                dry[read] = *src++;
                const auto &original = dry[(read + dry.size() - delay) % dry.size()];
                const auto &coded = wet[read];
                bypass += std::clamp(float(active.latency_matched_bypass) - bypass, -step, step);
                *dst++ = {original.left * bypass + coded.left * (1 - bypass),
                          original.right * bypass + coded.right * (1 - bypass)};
                if (++read == int(wet.size())) read = 0;
            }
            count -= used;
        }
        if (!ready) std::copy_n(src, count, dst);
    }
};

Ref<AudioEffectInstance> AudioEffectOpusCodec::_instantiate() {
    Ref<AudioEffectOpusCodecInstance> instance;
    instance.instantiate();
    instance->effect = Ref<AudioEffectOpusCodec>(this);
    instance->processor = memnew(AudioEffectOpusCodecInstance::Processor(int(AudioServer::get_singleton()->get_mix_rate())));
    if (!instance->processor->ready) ERR_PRINT("AudioEffectOpusCodec initialization failed, passing input through.");
    return instance;
}

AudioEffectOpusCodecInstance::~AudioEffectOpusCodecInstance() {
    if (processor) memdelete(processor);
}

int AudioEffectOpusCodecInstance::get_delay_frames() const {
    return processor ? processor->published_delay.load(std::memory_order_relaxed) : -1;
}

void AudioEffectOpusCodecInstance::_process(const void *src, AudioFrame *dst, int32_t count) {
    processor->process(effect->settings, static_cast<const AudioFrame *>(src), dst, count);
}

} // namespace godot
