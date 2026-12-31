# WebRTC conditioner

`TwoVoipConditioner` uses WebRTC for native mono voice. On Web or when
initialized with two channels, it downmixes and resamples without applying
voice effects. Check `has_voice_processing()` to enable or disable effect controls.
The mic helper still accepts its old backend argument. The conditioner now
chooses the path from the platform and channel count.

```gdscript
var conditioner := TwoVoipConditioner.new()
conditioner.initialize(chunk_ms, input_mix_rate, opus_sample_rate, 1)
conditioner.set_stream_delay_ms(render_to_capture_delay_ms)
var microphone_frames := AudioServer.get_input_frames(conditioner.get_input_chunk_size())
var opus_rate_frames := conditioner.condition(microphone_frames, render_frames)
assert(opus_rate_frames.size() == conditioner.get_output_chunk_size())
```

The microphone and render inputs are `PackedVector2Array` at the input mix
rate. The wrapper averages both sides to mono and returns a `PackedFloat32Array`
ready for `TwoVoipOpusEncoder.encode_chunk()`. For WebRTC, `chunk_ms` must
be a multiple of 10 ms. The output has the same duration at the requested rate.
The delay setter supplies an external estimate. `get_stream_delay_ms()`
returns WebRTC's estimated delay, or `-1` when unavailable. ERL and ERLE return
`NAN` when unavailable.

Native builds always include WebRTC APM. Web builds use browser microphone
conditioning. For example, on Linux:

```bash
scons build_dependencies platform=linux arch=x86_64 target=template_debug
scons platform=linux arch=x86_64 target=template_debug
godot4 --headless --path . --script res://tests/conditioner_smoke.gd
```
