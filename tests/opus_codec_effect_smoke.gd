extends SceneTree

# Run with --headless. Exercise the real mixer, including non-integral packet lengths.
var rate := int(AudioServer.get_mix_rate())
var effect := AudioEffectOpusCodec.new()
var before := AudioEffectCapture.new()
var after := AudioEffectCapture.new()
var player := AudioStreamPlayer.new()
var failures := 0


func _initialize():
	call_deferred("_run")


func _check(ok: bool, detail: String):
	if not ok:
		push_error(detail)
		failures += 1


func _run():
	var bus := AudioServer.bus_count
	AudioServer.add_bus()
	AudioServer.set_bus_name(bus, "CodecTest")
	AudioServer.set_bus_mute(bus, true)
	for tap in [before, after]:
		tap.buffer_length = 2.0
	for item in [before, effect, after]:
		AudioServer.add_bus_effect(bus, item)
	var instance = AudioServer.get_bus_effect_instance(bus, 1)
	root.add_child(player)
	player.bus = "CodecTest"
	var wav := AudioStreamWAV.new()
	wav.mix_rate = rate
	wav.format = AudioStreamWAV.FORMAT_16_BITS
	var pcm := PackedByteArray()
	var n := int(rate * 0.12)
	pcm.resize(n * 2)
	var phase := 0.0
	for i in n:
		pcm.encode_s16(2*i, roundi(6000 * sin(phase)))
		phase += TAU * lerpf(250, 3300, float(i) / n) / rate
	wav.data = pcm
	player.stream = wav
	effect.bitrate = 96000
	effect.application = 1
	for hz in [48000, 24000, 16000, 12000, 8000]:
		effect.opus_sample_rate = hz
		var dry := await _capture(true, n)
		_check(instance.get_delay_frames() == dry, "reported delay differs from bypass at %d Hz" % hz)
		var wet := await _capture(false, n)
		print("mix=", rate, " opus=", hz, " bypass=", dry, " encoded=", wet)
		_check(dry >= rate * 0.026 and dry < rate * 0.045, "unexpected dry delay")
		_check(abs(wet - dry) <= 3, "dry and wet mismatch at %d Hz" % hz)
		if hz == rate:
			_check(dry == roundi(rate * 0.0265), "native 20 ms framing and 6.5 ms lookahead")

	for index in 6:
		effect.frame_duration = index
		effect.channels = 1 + index % 2
		effect.application = index % 3
		effect.rate_control = index % 3
		effect.signal_type = index % 3
		effect.complexity = 2 * index
		effect.bandwidth = index
		effect.opus_sample_rate = 48000
		effect.dtx = index % 2 == 0
		effect.inband_fec = index % 2 == 1
		effect.packet_loss_percent = index * 5
		var delay := await _capture(true, n)
		_check(instance.get_delay_frames() == delay, "reported delay differs at frame duration %d" % index)
		var ms: float = [2.5, 5, 10, 20, 40, 60][index]
		var expected := ceilf(ms * rate / 1000) + roundf(rate * (0.0025 if index % 3 == 2 else 0.0065))
		_check(delay >= expected and delay <= expected + rate * 0.01, "frame duration %s: %d" % [ms, delay])
	await _live_edits(wav, 1)
	await _live_edits(wav, 2)
	print("AudioEffectOpusCodec failures: ", failures)
	quit(1 if failures else 0)


func _capture(bypass: bool, n: int) -> int:
	effect.latency_matched_bypass = bypass
	await create_timer(0.10).timeout
	AudioServer.lock()
	before.clear_buffer()
	after.clear_buffer()
	AudioServer.unlock()
	player.play()
	await create_timer(0.30).timeout
	var count := mini(before.get_frames_available(), after.get_frames_available())
	var a := before.get_buffer(count)
	var b := after.get_buffer(count)
	var start := 0
	while start < count and absf(a[start].x) < 0.0001:
		start += 1
	var best := -1
	var peak := 0.0
	for lag in range(mini(count - start - n, int(rate * 0.09))):
		var dot := 0.0
		for i in range(start, start + n, 23):
			dot += a[i].x * b[i + lag].x
		if dot > peak:
			peak = dot
			best = lag
	if best >= 0:
		var error := 0.0
		for i in range(start, start + n):
			var sample := b[i + best]
			_check(sample.is_finite() and sample.length() < 2, "invalid sample")
			error += absf(a[i].x - sample.x)
		_check((error < 0.0001) == bypass, "expected bit-identical dry and altered wet samples")
	return best

func _live_edits(wav: AudioStreamWAV, channels: int):
	# Run across many FIFO wraps and inspect every mixed sample, including transitions.
	wav.loop_mode = AudioStreamWAV.LOOP_FORWARD
	wav.loop_end = wav.data.size() / 2
	effect.frame_duration = 0
	effect.application = 1
	effect.dtx = false
	effect.signal_type = 0
	effect.rate_control = 0
	effect.inband_fec = false
	effect.packet_loss_percent = 0
	effect.bandwidth = 0
	effect.channels = channels
	effect.opus_sample_rate = 48000
	effect.latency_matched_bypass = false
	await create_timer(0.10).timeout
	player.play()
	await create_timer(0.12).timeout
	AudioServer.lock()
	before.clear_buffer()
	after.clear_buffer()
	AudioServer.unlock()
	for i in 50:
		effect.bitrate = 24000 + (i % 4) * 16000
		effect.complexity = i % 11
		effect.latency_matched_bypass = i % 4 == 0
		await create_timer(0.012).timeout
	var count := mini(before.get_frames_available(), after.get_frames_available())
	var capture := after.get_buffer(count)
	var reference := before.get_buffer(count)
	_check(capture.size() > rate / 2, "short live capture")
	var quiet := 0
	for sample in capture:
		if not sample.is_finite() or sample.length() > 2 or (channels == 1 and sample.x != sample.y):
			_check(false, "invalid stereo output during live edits")
			break
		quiet = quiet + 1 if sample.length() < 0.00001 else 0
		if quiet > 8:
			_check(false, "gap during live edits")
			break
	# Compare one early and one late window. Fractional packet lengths must
	# never be rounded independently, even if the mixer block size changes.
	var delays := []
	for offset in [0, count - 2500]:
		var best := -1
		var peak := 0.0
		for lag in range(100, 800):
			var dot := 0.0
			for i in range(offset, offset + 1600, 7):
				dot += reference[i].x * capture[i + lag].x
			if dot > peak:
				peak = dot
				best = lag
		delays.append(best)
	print("live edits: ", channels, " channels, early/late delays ", delays)
	_check(delays[0] > 0 and abs(delays[0] - delays[1]) <= 3, "packet timing drift")
	player.stop()
	await create_timer(0.15).timeout
