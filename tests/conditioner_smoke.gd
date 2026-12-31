extends SceneTree


func _initialize() -> void:
	const INPUT_RATE := 44100
	const OUTPUT_RATE := 48000
	const INPUT_CHUNK := 882
	const OUTPUT_CHUNK := 960
	const ECHO_DELAY := INPUT_RATE * 60 / 1000
	var source := PackedFloat32Array()
	source.resize(INPUT_RATE * 6)
	var noise_state := 7
	for frame in range(source.size()):
		noise_state = (noise_state * 1103515245 + 12345) & 0x7fffffff
		source[frame] = (noise_state / float(0x7fffffff) - 0.5) * 0.3

	var conditioner := TwoVoipConditioner.new()
	assert(is_nan(conditioner.get_echo_return_loss_db()))
	assert(is_nan(conditioner.get_echo_return_loss_enhancement_db()))
	conditioner.set_echo_cancel_enabled(true)
	conditioner.set_denoising_level(TwoVoipConditioner.DENOISING_MODERATE)
	conditioner.set_agc_enabled(true)
	assert(conditioner.initialize(20, INPUT_RATE, OUTPUT_RATE, 1) == OK)
	assert(conditioner.has_voice_processing())
	assert(conditioner.get_input_chunk_size() == INPUT_CHUNK)
	assert(conditioner.get_output_chunk_size() == OUTPUT_CHUNK)
	conditioner.set_denoising_level(TwoVoipConditioner.DENOISING_DISABLED)
	conditioner.set_agc_enabled(false)
	conditioner.set_echo_cancel_enabled(false)
	conditioner.set_echo_cancel_enabled(true)
	conditioner.set_denoising_level(TwoVoipConditioner.DENOISING_MODERATE)
	conditioner.set_agc_enabled(true)
	var input_energy := 0.0
	var output_energy := 0.0
	var input_frames := 0
	var output_frames := 0
	for chunk in range(250):
		var microphone := PackedVector2Array()
		var playback := PackedVector2Array()
		microphone.resize(INPUT_CHUNK)
		playback.resize(INPUT_CHUNK)
		for frame in range(INPUT_CHUNK):
			var source_frame := chunk * INPUT_CHUNK + frame
			var playback_sample := source[source_frame]
			var microphone_sample := source[maxi(0, source_frame - ECHO_DELAY)] * 0.55
			playback[frame] = Vector2(0.0, playback_sample * 2.0)
			microphone[frame] = Vector2(microphone_sample * 1.5, microphone_sample * 0.5)
		var conditioned := conditioner.condition(microphone, playback)
		assert(conditioned.size() == OUTPUT_CHUNK)
		if chunk % 25 == 24:
			print("AEC at %.1f s: delay %d ms, ERL %.2f dB, ERLE %.2f dB" % [
				(chunk + 1) * 0.02, conditioner.get_stream_delay_ms(),
				conditioner.get_echo_return_loss_db(), conditioner.get_echo_return_loss_enhancement_db()])
		if chunk >= 150:
			for frame in microphone:
				input_energy += ((frame.x + frame.y) * 0.5) ** 2
				input_frames += 1
			for frame in conditioned:
				output_energy += frame * frame
				output_frames += 1

	var energy_ratio := (output_energy / output_frames) / (input_energy / input_frames)
	assert(energy_ratio < 0.1)
	assert(is_finite(conditioner.get_echo_return_loss_db()))
	assert(is_finite(conditioner.get_echo_return_loss_enhancement_db()))
	assert(conditioner.get_peak() > 0.0)
	assert(conditioner.get_rms() > 0.0)

	# A short AudioEffectCapture frontier is completed from the tail retained
	# from the preceding render block rather than dropping the microphone block.
	var microphone := PackedVector2Array()
	var short_playback := PackedVector2Array()
	microphone.resize(INPUT_CHUNK)
	short_playback.resize(INPUT_CHUNK - 37)
	assert(conditioner.condition(microphone, short_playback).size() == OUTPUT_CHUNK)
	conditioner.set_echo_cancel_enabled(false)
	assert(conditioner.condition(microphone, PackedVector2Array()).size() == OUTPUT_CHUNK)
	var native_rate_conditioner := TwoVoipConditioner.new()
	assert(native_rate_conditioner.initialize(20, INPUT_RATE, INPUT_RATE, 1) == OK)
	microphone.fill(Vector2(0.0, 0.2))
	var mono_output := native_rate_conditioner.condition(microphone, short_playback)
	assert(mono_output.size() == INPUT_CHUNK)
	assert(absf(mono_output[-1] - 0.1) < 0.001)
	print("WebRTC mono 44.1 to 48 kHz smoke passed (energy ratio %.4f)" % energy_ratio)
	quit(0)
