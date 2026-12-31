extends SceneTree


func _initialize() -> void:
	var encoder := TwoVoipOpusEncoder.new()
	assert(encoder.initialize(48000, 2, 960) == ERR_INVALID_PARAMETER)
	assert(encoder.initialize(48000, 1, 960) == OK)
	assert(encoder.set_bitrate(12000) == OK)
	assert(encoder.set_complexity(5) == OK)
	assert(encoder.set_signal_type(TwoVoipOpusEncoder.SIGNAL_VOICE) == OK)
	assert(encoder.set_inband_perc(-1) == OK)
	var frames := PackedFloat32Array()
	frames.resize(960)
	for frame in range(frames.size()):
		var sample := 0.1 * sin(TAU * 440.0 * frame / 48000.0)
		frames[frame] = sample
	var prefix := PackedByteArray([23])
	var packet := encoder.encode_chunk(frames, prefix)
	assert(packet.size() > prefix.size())
	assert(packet[0] == prefix[0])
	assert(encoder.encode_chunk(frames.slice(1), prefix).is_empty())
	encoder.reset()

	var original := frames.duplicate()
	encoder.set_gain(0.5)
	assert(encoder.get_gain() == 0.5)
	var quieter := encoder.encode_chunk(frames, prefix)
	assert(frames == original)
	assert(quieter != packet)
	encoder.reset()
	encoder.set_gain(1.0)
	for i in frames.size():
		frames[i] *= 0.5
	assert(encoder.encode_chunk(frames, prefix) == quieter)
	print("Mono Opus gain and source preservation passed")
	quit(0)
