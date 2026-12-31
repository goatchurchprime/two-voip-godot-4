extends Node

signal hash_response_ready(packet: PackedByteArray)

var audioplayeropus = null
var audiostreamopus : AudioStreamOpus = null
var audio_stream_playback_opus : AudioStreamPlaybackOpus = null

# Consider looking at netem for simulating network traffic
# https://man7.org/linux/man-pages/man8/tc-netem.8.html

#frametimems = opusframesize*1000.0/opusframesize
var audioserveroutputlatency = AudioServer.get_output_latency()
@export var audio_buffer_lag_time_target = 0.6
@export var audio_buffer_length = 3.0
@export_range(1.0, 2.0, 0.01) var maximum_playout_recovery_speed = 1.08
@export var maximum_simultaneous_episodes = 3
@export var stale_episode_timeout = 4.0
@export var missing_footer_timeout = 4.0

var lenchunkprefix = TwoVoipPacket.CHUNK_SEQUENCE_PREFIX_SIZE
var opusstreamcount = 0
var inopusstream = false
var audio_packets_base64 = false
var opusframecount = 0
var outputsumsquares : float = 0.0
var outputrms : float = 0.0
var opusframesize = 960
var tailframenumber = 0
var playbackstartframenumber = 0
var episodefirstframenumber = 0
var source_next_frame_count: int = 0
var source_next_frame_time_usec: int = 0
var source_packet_first_frame_time_usec: int = 0
var source_bitrate = 0
const REORDER_DISPLAY_SLOT_COUNT := 4
@onready var packet_orderer = get_node_or_null("PacketOrderer")
var cached_stream_header: Array = []
var fabricated_start_active := false
var fabricated_start_draining := false
var fabricated_start_commit_pending := false
var last_episode_packet_arrival_usec := 0
var opus_sample_rate = 48000
var opus_channels = 2
var decoded_frame_max_values := PackedFloat32Array()
var playback_padding_end_frame = 0
var playback_clock_anchor_ticks_usec = 0
var playback_clock_anchor_speaker_frame = 0
var playback_underflow_baseline = 0
var playout_recovery_target_frames = 0
var playout_delay_extension_usec = 0
var source_clock_offset_estimate_usec := 0
var source_clock_offset_lower_bound_usec := 0
var source_clock_offset_upper_bound_usec := 0
var source_clock_offset_uncertainty_usec := 0
var source_clock_probe_rtt_usec := 0
var source_clock_probe_valid := false
var source_clock_unix_estimate_usec := 0
var source_clock_unix_estimate_valid := false
var source_clock_estimate_minus_unix_usec := 0
var source_clock_revision_reason := "uninitialized"
var source_clock_offset_bound_valid := false
var source_clock_offset_revision_count := 0
const PLAYBACK_CLOCK_STALL_TOLERANCE_USEC := 80000
const SOURCE_CLOCK_REFERENCE_TUNING_TOLERANCE_USEC := 10000
const SOURCE_CLOCK_REFERENCE_DEBUG_TOLERANCE_USEC := 50000
const DISPLAY_EMPTY := -1.0
const DISPLAY_RESERVE := -2.0
const DISPLAY_SOURCE_GAP := -3.0
const DISPLAY_FEC := -4.0
const DISPLAY_LOSS := -5.0

var timing_meter: TwoVoipTimingMeter = null
var initial_playout_padding_aligned := false
var initial_playout_declared_lead_frame_count := 0
var initial_playout_lead_frame_count := 0
var initial_playout_lead_end_frame_count := 0
var initial_playout_skipped_frame_count := 0
var initial_wire_packets_to_skip := 0
var initial_start_arrival_timeline_usec := 0
var initial_playout_timeline_started := false
var initial_packet_arrival_timeline_usec := 0

func _ready():
	if not TwoVoip.native_version_is_compatible():
		return
	audioplayeropus = get_parent().findaudioplayer() if get_parent().has_method("findaudioplayer") else get_parent()
	if audioplayeropus.has_method("set_stream"):
		audiostreamopus = AudioStreamOpus.new()
		audioplayeropus.set_stream(audiostreamopus)
		audioplayeropus.max_polyphony = maximum_simultaneous_episodes
	else:
		audioplayeropus = null
		assert(false, "Audiostream player not found!")


func _exit_tree():
	if packet_orderer:
		packet_orderer.clear()
		packet_orderer = null
	audio_stream_playback_opus = null
	audiostreamopus = null
	audioplayeropus = null
	timing_meter = null


func create_episode_playback() -> bool:
	audioplayeropus.play()  # Every talking episode gets its own playback.
	audio_stream_playback_opus = audioplayeropus.get_stream_playback()
	var result = audio_stream_playback_opus.initialize(opus_sample_rate, opus_channels,
			opusframesize, audio_buffer_length, stale_episode_timeout)
	if result != OK:
		push_error("Could not initialize Opus playback: %s" % error_string(result))
		audio_stream_playback_opus.stop()
		audio_stream_playback_opus = null
		return false
	var recovery_target_frames := roundi(maxf(0.0,
			audio_buffer_lag_time_target - audioserveroutputlatency) * opus_sample_rate)
	result = _configure_playout_recovery_target(recovery_target_frames)
	if result != OK:
		push_error("Could not configure Opus playout recovery: %s" % error_string(result))
		audio_stream_playback_opus.stop()
		audio_stream_playback_opus = null
		return false
	set_sinewave_out(sinewaveoutmode)
	return true


func _configure_playout_recovery_target(target_frames: int) -> Error:
	playout_recovery_target_frames = maxi(0, target_frames)
	return audio_stream_playback_opus.configure_playout_recovery(
			playout_recovery_target_frames, maximum_playout_recovery_speed)

func setrecopusvalues(new_opus_sample_rate, new_opus_channels, new_opus_frame_size):
	opus_sample_rate = new_opus_sample_rate
	opus_channels = new_opus_channels
	opusframesize = new_opus_frame_size
	decoded_frame_max_values.resize(max(1,
			ceili(max(2.0, audio_buffer_length) * opus_sample_rate / opusframesize)))
	decoded_frame_max_values.fill(DISPLAY_EMPTY)
	if timing_meter:
		timing_meter.configure(opus_sample_rate, opusframesize)

func _set_diagnostic_trigger(trigger: String):
	if timing_meter:
		timing_meter.set_trigger(trigger)

func init_voip_speaker(p_timing_meter: TwoVoipTimingMeter = null):
	timing_meter = p_timing_meter
	if timing_meter:
		timing_meter.bind_speaker(self)

func queue_playout_delay(next_frame_time_usec: int) -> int:
	var frame_age := (Time.get_ticks_usec() - next_frame_time_usec \
			- source_clock_offset_estimate_usec) / 1000000.0
	var padding_frames := roundi(max(0.0,
			audio_buffer_lag_time_target - audioserveroutputlatency - frame_age) \
			* opus_sample_rate)
	padding_frames = min(padding_frames,
			max(0, audio_stream_playback_opus.available_space_frames() - opusframesize))
	if audio_stream_playback_opus.push_silence(padding_frames) != padding_frames:
		push_error("Could not queue Opus playout delay")
		return 0
	return padding_frames

func queue_initial_playout_delay(start_arrival_timeline: float) -> int:
	# No audio has been decoded when this is called. The packets are appended
	# afterwards, so subtracting their duration here would count them twice.
	var padding_frames := calculate_initial_playout_padding_frames(
			start_arrival_timeline)
	padding_frames = min(padding_frames,
			max(0, audio_stream_playback_opus.available_space_frames() - opusframesize))
	if audio_stream_playback_opus.push_silence(padding_frames) != padding_frames:
		push_error("Could not queue initial Opus playout delay")
		return 0
	return padding_frames

func calculate_initial_playout_padding_frames(
		start_arrival_timeline: float) -> int:
	return roundi(maxf(0.0,
			audio_buffer_lag_time_target - audioserveroutputlatency \
			- start_arrival_timeline) * opus_sample_rate)

func trim_initial_lead_to_target():
	var chunk_time: float = opusframesize / float(opus_sample_rate)
	var usable_lead_time: float = maxf(0.0, audio_buffer_lag_time_target \
			- audioserveroutputlatency \
			- TwoVoipPacket.ACQUISITION_TIME_ESTIMATE)
	# Keep at least one chunk of real zero padding between retained history and
	# the acquisition edge. Any older declared lead packets are intentionally
	# skipped, with the source counter and timestamp advanced by the same amount.
	var maximum_lead_frames: int = maxi(0,
			floori(usable_lead_time / chunk_time) - 1)
	var skip_frames: int = maxi(0,
			initial_playout_lead_frame_count - maximum_lead_frames)
	initial_playout_skipped_frame_count = skip_frames
	initial_wire_packets_to_skip = skip_frames
	initial_playout_lead_frame_count -= skip_frames
	source_next_frame_count += skip_frames
	source_next_frame_time_usec += roundi(skip_frames * chunk_time * 1000000.0)

func mark_initial_playout_padding_aligned():
	# The first real packet performs the one and only padding calculation.
	# Reaching the initial batch/lead boundary merely marks that controlled fill
	# complete; later arrivals must not add a second block of silence.
	initial_playout_padding_aligned = true

func get_effective_playout_lag_target() -> float:
	return audio_buffer_lag_time_target + playout_delay_extension_usec / 1000000.0

func observe_source_clock_reference(arrival_time_usec: int,
		source_time_usec: int, known_delay_usec: int,
		diagnose_reference_change := false) -> int:
	var candidate_upper_bound := arrival_time_usec - source_time_usec \
			- known_delay_usec
	if timing_meter:
		timing_meter.source_clock_offset_observation_count += 1
	if not source_clock_offset_bound_valid:
		source_clock_offset_estimate_usec = candidate_upper_bound
		source_clock_offset_lower_bound_usec = candidate_upper_bound
		source_clock_offset_upper_bound_usec = candidate_upper_bound
		source_clock_offset_bound_valid = true
		source_clock_offset_revision_count += 1
		source_clock_revision_reason = "provisional one-way START reference"
	elif timing_meter and diagnose_reference_change and not source_clock_probe_valid:
		timing_meter._check_clock_reference(candidate_upper_bound - source_clock_offset_estimate_usec)
	return arrival_time_usec - source_time_usec \
			- source_clock_offset_estimate_usec


func set_source_clock_estimate(estimate_usec: int, lower_bound_usec: int,
		upper_bound_usec: int, round_trip_usec: int, reason: String,
		unix_estimate_usec: int = 0, unix_estimate_valid := false):
	assert(lower_bound_usec <= estimate_usec)
	assert(estimate_usec <= upper_bound_usec)
	if timing_meter:
		timing_meter.source_clock_last_revision_usec = source_clock_offset_estimate_usec - estimate_usec if source_clock_offset_bound_valid else 0
	source_clock_offset_estimate_usec = estimate_usec
	source_clock_offset_lower_bound_usec = lower_bound_usec
	source_clock_offset_upper_bound_usec = upper_bound_usec
	source_clock_offset_uncertainty_usec = maxi(
			estimate_usec - lower_bound_usec,
			upper_bound_usec - estimate_usec)
	source_clock_probe_rtt_usec = round_trip_usec
	source_clock_probe_valid = true
	source_clock_unix_estimate_usec = unix_estimate_usec
	source_clock_unix_estimate_valid = unix_estimate_valid
	source_clock_estimate_minus_unix_usec = estimate_usec - unix_estimate_usec \
			if unix_estimate_valid else 0
	source_clock_offset_bound_valid = true
	source_clock_revision_reason = reason
	source_clock_offset_revision_count += 1
	_set_diagnostic_trigger("clock probe → offset %+.1f ± %.1f ms" % [
			estimate_usec / 1000.0,
			source_clock_offset_uncertainty_usec / 1000.0])

func observe_source_clock_timing(arrival_time_usec: int,
		source_time_usec: int) -> int:
	var selected_timeline_usec := arrival_time_usec - source_time_usec - source_clock_offset_estimate_usec
	if timing_meter:
		timing_meter._record_clock_timing(selected_timeline_usec)
	return selected_timeline_usec

func _reset_playback_clock_anchor():
	playback_clock_anchor_ticks_usec = Time.get_ticks_usec()
	playback_clock_anchor_speaker_frame = \
			audio_stream_playback_opus.get_frame_number_actually_in_speaker() \
			if audio_stream_playback_opus else 0

func _reset_playback_underflow_baseline():
	playback_underflow_baseline = audio_stream_playback_opus.get_underflow_frames() \
			if audio_stream_playback_opus else 0

func _sync_playout_recovery_position():
	if audio_stream_playback_opus == null:
		return
	var remaining_frames: int = maxi(0,
			audio_stream_playback_opus.get_playout_recovery_remaining_frames())
	playout_delay_extension_usec = roundi(
			remaining_frames * 1000000.0 / opus_sample_rate)


func _account_playback_underflow():
	if audio_stream_playback_opus == null:
		return
	_sync_playout_recovery_position()
	if timing_meter:
		timing_meter._account_playback_recovery()
	var underflow_total: int = audio_stream_playback_opus.get_underflow_frames()
	var new_underflow_frames := maxi(0, underflow_total - playback_underflow_baseline)
	playback_underflow_baseline = underflow_total
	if new_underflow_frames == 0:
		return
	var mix_rate := AudioServer.get_mix_rate()
	if mix_rate <= 0.0:
		return
	var extension_usec := roundi(new_underflow_frames * 1000000.0 / mix_rate)
	var recovery_frames := roundi(new_underflow_frames * opus_sample_rate / mix_rate)
	var recovery_remaining: int = audio_stream_playback_opus.request_playout_recovery(
			recovery_frames)
	_sync_playout_recovery_position()
	_set_diagnostic_trigger("input starvation → recover %.0f ms (%.0f ms pending)" % [
			extension_usec / 1000.0,
			maxi(0, recovery_remaining) * 1000.0 / opus_sample_rate])

func _account_playback_clock_stall(stalled_usec: int):
	if stalled_usec <= 0 or audio_stream_playback_opus == null:
		return
	var recovery_frames := roundi(stalled_usec * opus_sample_rate / 1000000.0)
	var recovery_remaining: int = audio_stream_playback_opus.request_playout_recovery(
			recovery_frames)
	_sync_playout_recovery_position()
	_set_diagnostic_trigger("local playback pause → recover %.0f ms (%.0f ms pending)" % [
			stalled_usec / 1000.0,
			maxi(0, recovery_remaining) * 1000.0 / opus_sample_rate])
	if timing_meter:
		timing_meter._record_stall(stalled_usec)

func _playback_clock_stall_usec() -> int:
	if audio_stream_playback_opus == null or playback_clock_anchor_ticks_usec == 0:
		return 0
	# With no decoded input available, a stationary source-frame position is
	# normal starvation, not proof that local playback paused. Start a fresh
	# comparison when input resumes.
	if audio_stream_playback_opus.queue_length_frames() == 0:
		_reset_playback_clock_anchor()
		return 0
	var elapsed_usec: int = Time.get_ticks_usec() - playback_clock_anchor_ticks_usec
	var elapsed_speaker_frames: int = \
			audio_stream_playback_opus.get_frame_number_actually_in_speaker() \
			- playback_clock_anchor_speaker_frame
	var speaker_elapsed_usec := roundi(
			elapsed_speaker_frames * 1000000.0 / opus_sample_rate)
	return maxi(0, elapsed_usec - speaker_elapsed_usec)

func restart_episode_playback(reason := "playback stopped") -> bool:
	if not inopusstream:
		return false
	if audio_stream_playback_opus and audio_stream_playback_opus.is_playing():
		audio_stream_playback_opus.stop()
	if not create_episode_playback():
		return false
	var next_frame_time_usec := source_next_frame_time_usec \
			+ int((opusframecount - source_next_frame_count) * opusframesize \
			* 1000000.0 / opus_sample_rate)
	var padding_frames := queue_playout_delay(next_frame_time_usec)
	if _configure_playout_recovery_target(padding_frames) != OK:
		push_error("Could not update Opus recovery target")
		return false
	playbackstartframenumber = tailframenumber - padding_frames
	playback_padding_end_frame = tailframenumber
	if timing_meter:
		timing_meter._set_playout_timeline_offset(next_frame_time_usec)
		timing_meter._episode.playback_restart_count += 1
	_reset_playback_clock_anchor()
	_reset_playback_underflow_baseline()
	_set_diagnostic_trigger("local %s → replace playback" % reason)
	return true

func ensure_episode_playback(required_space_frames := 0) -> bool:
	_account_playback_underflow()
	if audio_stream_playback_opus == null or not audio_stream_playback_opus.is_playing():
		return restart_episode_playback("starvation")
	var stalled_usec := _playback_clock_stall_usec()
	if stalled_usec > PLAYBACK_CLOCK_STALL_TOLERANCE_USEC:
		_account_playback_clock_stall(stalled_usec)
	# Each packet gives us a fresh short comparison between monotonic time and
	# the independently advancing audio clock. This prevents harmless fractional
	# rate error from accumulating until it resembles a pause.
	_reset_playback_clock_anchor()
	if required_space_frames > audio_stream_playback_opus.available_space_frames():
		# A local pause can release more queued packets than this bounded playback
		# can hold. Replace the local backlog, but retain the wire episode, source
		# counters and reorder window.
		return restart_episode_playback("backlog overflow")
	return true

func start_playback_timeline(next_frame_count: int, next_frame_time_usec: int,
		start_arrival_timeline_usec: int, local_arrival_time_usec: int):
	var padding_frames := queue_initial_playout_delay(
			start_arrival_timeline_usec / 1000000.0)
	if _configure_playout_recovery_target(padding_frames) != OK:
		push_error("Could not update initial Opus recovery target")
	opusframecount = next_frame_count
	tailframenumber = opusframecount * opusframesize
	episodefirstframenumber = tailframenumber
	playbackstartframenumber = tailframenumber - padding_frames
	playback_padding_end_frame = tailframenumber
	source_next_frame_time_usec = next_frame_time_usec
	if timing_meter:
		timing_meter._set_playout_timeline_offset(next_frame_time_usec, local_arrival_time_usec, true)
	_reset_playback_clock_anchor()
	_reset_playback_underflow_baseline()

func start_initial_playback_from_packet(arrival_time_usec: int,
		source_time_usec: int, packet_frame_count: int) -> bool:
	if initial_playout_timeline_started:
		return true
	if (audio_stream_playback_opus == null \
			or not audio_stream_playback_opus.is_playing()) \
			and not create_episode_playback():
		return false
	initial_packet_arrival_timeline_usec = observe_source_clock_timing(
			arrival_time_usec, source_time_usec)
	# Playback is anchored at source_next_frame_count, which can precede the
	# first packet received when startup packets are reordered. Convert that
	# packet's measured age to the anchor frame exactly once.
	initial_start_arrival_timeline_usec = initial_packet_arrival_timeline_usec \
			+ roundi((packet_frame_count - source_next_frame_count) \
			* opusframesize * 1000000.0 / opus_sample_rate)
	start_playback_timeline(
			source_next_frame_count,
			source_next_frame_time_usec,
			initial_start_arrival_timeline_usec,
			arrival_time_usec)
	initial_playout_timeline_started = true
	_set_diagnostic_trigger("first audio → establish playout timeline")
	return true

func push_silent_opus_frames(frame_count: int) -> bool:
	if frame_count <= 0:
		return true
	var silent_sample_frames: int = frame_count * opusframesize
	if not ensure_episode_playback(silent_sample_frames) or audio_stream_playback_opus.push_silence(silent_sample_frames) != silent_sample_frames:
		push_warning("Not enough playback buffer space for %d silent Opus frames" % frame_count)
		return false
	for frame in range(opusframecount, opusframecount + frame_count):
		decoded_frame_max_values[frame % decoded_frame_max_values.size()] = \
				DISPLAY_SOURCE_GAP
	opusframecount += frame_count
	tailframenumber += silent_sample_frames
	_set_diagnostic_trigger("MID → insert %d source-gap chunk%s" % [frame_count, "" if frame_count == 1 else "s"])
	return true

func report_opus_error(opus_err):
	if opus_err == -4:
		push_error("OPUS_INVALID_PACKET")
	elif opus_err == -1:
		push_error("OPUS_BAD_ARG")
	else:
		push_error("OPUS_ERR")

func push_opus_packet(packet: PackedByteArray, begin: int, decode_fec: int):
	if not ensure_episode_playback(opusframesize):
		return -1
	var decoded_frames = audio_stream_playback_opus.push_opus_packet(packet, begin, decode_fec)
	if decoded_frames < 0:
		report_opus_error(decoded_frames)
	else:
		assert (tailframenumber == opusframecount*opusframesize)
		var chunk_index = int(tailframenumber / opusframesize)
		decoded_frame_max_values[chunk_index % decoded_frame_max_values.size()] = \
				DISPLAY_FEC if decode_fec \
				else audio_stream_playback_opus.get_tail_max(opusframesize)
		outputsumsquares += audio_stream_playback_opus.get_tail_sum_squares(opusframesize)
		tailframenumber += decoded_frames
		if decode_fec:
			_set_diagnostic_trigger("missing packet → Opus FEC")
	return decoded_frames


func _push_missing_frame(recovery_packet, truefec) -> bool:
	if timing_meter:
		timing_meter._episode.missing_packet_count += 1
	if recovery_packet != null:
		if push_opus_packet(recovery_packet, lenchunkprefix, 1 if truefec else 2) < 0:
			return false
		if timing_meter:
			timing_meter._episode.fec_recovery_count += 1
		return true
	if not ensure_episode_playback(opusframesize) \
			or audio_stream_playback_opus.push_silence(opusframesize) != opusframesize:
		return false
	assert(tailframenumber == opusframecount * opusframesize)
	decoded_frame_max_values[opusframecount % decoded_frame_max_values.size()] = DISPLAY_LOSS
	tailframenumber += opusframesize
	if timing_meter:
		timing_meter._episode.loss_silence_count += 1
		timing_meter.set_trigger("missing packet → silence")
	return true


func _discard_initial_lead_packet(received: TwoVoipPacket.ReceivedPacket) -> bool:
	if initial_wire_packets_to_skip <= 0 \
			or received.frame_count >= source_next_frame_count:
		return false
	initial_wire_packets_to_skip -= 1
	return true


func _observe_audio_arrival(received: TwoVoipPacket.ReceivedPacket) -> bool:
	if received.timing_observed:
		return true
	received.source_time_usec = source_next_frame_time_usec \
			+ int((received.frame_count - source_next_frame_count) * opusframesize \
			* 1000000.0 / opus_sample_rate)
	var first_timeline_packet := not initial_playout_timeline_started
	var playout_arrival_time_usec := received.playout_arrival_time_usec \
			if received.playout_arrival_time_usec > 0 \
			else received.arrival_time_usec
	if first_timeline_packet and not start_initial_playback_from_packet(
			playout_arrival_time_usec, received.source_time_usec,
			received.frame_count):
		return false
	received.arrival_timeline_usec = observe_source_clock_timing(
			received.arrival_time_usec, received.source_time_usec)
	received.timing_observed = true
	if timing_meter:
		timing_meter.record_packet_arrival(
				received.arrival_time_usec, received.source_time_usec,
				received.arrival_timeline_usec)
		timing_meter._check_pending_mid_audio(received.arrival_time_usec, received.frame_count)
	return true


func get_pending_packet_count() -> int:
	return packet_orderer.pending_count() if packet_orderer else 0


func get_preheader_packet_count() -> int:
	return packet_orderer.preheader_count() if packet_orderer else 0


func get_reorder_slot_occupied(offset: int) -> bool:
	return packet_orderer.reorder_slot_occupied(offset) if packet_orderer else false


func force_pending_packet_deadline():
	if packet_orderer:
		_update_packet_orderer_state()
		while packet_orderer.has_next_packet_order(true):
			receive_audio_packet_ordered(packet_orderer.next_packet_order())
			_update_packet_orderer_state()
		_apply_packet_orderer_diagnostic()
		_finish_fabricated_start_drain()

func get_frame_max(frame_number: int) -> float:
	if frame_number < episodefirstframenumber or opusframesize <= 0 \
			or decoded_frame_max_values.is_empty():
		return 0.0
	var chunk_index := int(frame_number / opusframesize)
	return maxf(0.0,
			decoded_frame_max_values[chunk_index % decoded_frame_max_values.size()])

func get_incoming_bitrate() -> int:
	return source_bitrate

func get_playout_lag_time() -> float:
	if audio_stream_playback_opus == null:
		return 0.0
	return audioserveroutputlatency \
			+ audio_stream_playback_opus.queue_length_frames() * 1.0 / opus_sample_rate

func external_end_stream():
	if inopusstream:
		print(":externally ending the stream at cutout")
		var footer := TwoVoipPacket.make_footer(opusstreamcount, opusframecount, 0.0, -1.0)
		receive_audio_packet(TwoVoipPacket.encode_control_packet(footer))

func _mid_timeline_residual_usec(next_frame_count: int, next_frame_time_usec: int) -> int:
	if source_next_frame_time_usec == 0:
		return 0
	var frame_usec := roundi(opusframesize * 1000000.0 / opus_sample_rate)
	var expected_time_usec := source_next_frame_time_usec \
			+ (next_frame_count - source_next_frame_count) * frame_usec
	return next_frame_time_usec - expected_time_usec

func _receive_audio_control_packet_in_order(control_packet: Array, arrival_time_usec: int):
	if control_packet.is_empty():
		push_warning("Invalid TwoVoIP control packet")
		return
	var packet_type = control_packet[0]
	if packet_type == TwoVoipPacket.TYPE_START:
		if not TwoVoipPacket.header_is_valid(control_packet):
			push_warning("Unsupported or malformed TwoVoIP stream header")
			return
		if audio_stream_playback_opus:
			audio_stream_playback_opus.stop()
			audio_stream_playback_opus = null
		setrecopusvalues(
				int(control_packet[TwoVoipPacket.HeaderField.OPUS_SAMPLE_RATE]),
				int(control_packet[TwoVoipPacket.HeaderField.OPUS_CHANNELS]),
				int(control_packet[TwoVoipPacket.HeaderField.OPUS_FRAME_SIZE]))
		lenchunkprefix = int(control_packet[TwoVoipPacket.HeaderField.CHUNK_PREFIX_LENGTH])
		opusstreamcount = int(control_packet[TwoVoipPacket.HeaderField.OPUS_STREAM_COUNT])
		source_next_frame_count = int(control_packet[TwoVoipPacket.HeaderField.NEXT_FRAME_COUNT])
		source_next_frame_time_usec = int(control_packet[TwoVoipPacket.HeaderField.NEXT_FRAME_TIME_USEC])
		source_packet_first_frame_time_usec = 0
		source_bitrate = int(control_packet[TwoVoipPacket.HeaderField.OPUS_BITRATE])
		audio_packets_base64 = TwoVoipPacket.header_uses_base64(control_packet)
		initial_playout_declared_lead_frame_count = \
				TwoVoipPacket.header_lead_frame_count(control_packet)
		initial_playout_lead_frame_count = \
				initial_playout_declared_lead_frame_count
		initial_playout_lead_end_frame_count = source_next_frame_count \
				+ initial_playout_lead_frame_count
		initial_wire_packets_to_skip = 0
		initial_playout_skipped_frame_count = 0
		opusframecount = 0
		outputsumsquares = 0.0
		outputrms = 0.0
		tailframenumber = 0
		playbackstartframenumber = 0
		episodefirstframenumber = 0
		inopusstream = true
		initial_playout_padding_aligned = false
		initial_playout_timeline_started = false
		initial_packet_arrival_timeline_usec = 0
		playout_delay_extension_usec = 0
		last_episode_packet_arrival_usec = Time.get_ticks_usec()
		# START announces the first sample timestamp before that audio packet has
		# completed acquisition. It is therefore the zero-delay clock reference;
		# the first real packet measures acquisition plus delivery from that point.
		observe_source_clock_reference(
				arrival_time_usec, source_next_frame_time_usec, 0,
				not source_clock_probe_valid)
		trim_initial_lead_to_target()
		opusframecount = source_next_frame_count
		tailframenumber = opusframecount * opusframesize
		episodefirstframenumber = tailframenumber
		if timing_meter:
			timing_meter.begin_episode()
			timing_meter.set_trigger("START → await first audio")
	elif packet_type == TwoVoipPacket.TYPE_MID:
		if not TwoVoipPacket.mid_is_valid(control_packet):
			push_warning("Malformed TwoVoIP mid-stream update")
			return
		if not inopusstream or int(control_packet[TwoVoipPacket.MidField.OPUS_STREAM_COUNT]) != opusstreamcount:
			return
		if not ensure_episode_playback():
			return
		var mid_next_frame_count := int(control_packet[TwoVoipPacket.MidField.NEXT_FRAME_COUNT])
		var mid_next_frame_time_usec := int(control_packet[TwoVoipPacket.MidField.NEXT_FRAME_TIME_USEC])
		if mid_next_frame_count < opusframecount:
			_set_diagnostic_trigger("stale MID → ignore")
			return
		var mid_time_residual_usec := _mid_timeline_residual_usec(
				mid_next_frame_count, mid_next_frame_time_usec)
		if timing_meter:
			timing_meter._record_mid(mid_next_frame_count, arrival_time_usec, mid_time_residual_usec)
		# The frame counter defines the time grid even when the MID timestamp is wrong.
		mid_next_frame_time_usec -= mid_time_residual_usec
		source_next_frame_count = mid_next_frame_count
		source_next_frame_time_usec = mid_next_frame_time_usec
		source_bitrate = int(control_packet[TwoVoipPacket.MidField.OPUS_BITRATE])
		if source_next_frame_count > opusframecount:
			push_silent_opus_frames(source_next_frame_count - opusframecount)
	elif packet_type == TwoVoipPacket.TYPE_END:
		if not TwoVoipPacket.footer_is_valid(control_packet):
			push_warning("Malformed TwoVoIP stream footer")
			return
		if int(control_packet[TwoVoipPacket.FooterField.OPUS_STREAM_COUNT]) != opusstreamcount:
			return
		if audio_stream_playback_opus:
			audio_stream_playback_opus.finish_episode()
		var outputframecount = tailframenumber - episodefirstframenumber
		outputrms = sqrt(outputsumsquares/outputframecount) if outputframecount > 0 else 0.0
		control_packet[TwoVoipPacket.FooterField.RMS] = outputrms
		if timing_meter:
			timing_meter._report_episode_end()
		inopusstream = false
		fabricated_start_active = false
		return control_packet
	elif packet_type == TwoVoipPacket.TYPE_HASH_REQUEST:
		if not TwoVoipPacket.hash_request_is_valid(control_packet):
			push_warning("Malformed decoded-audio hash request")
			return
		if int(control_packet[TwoVoipPacket.HashRequestField.OPUS_STREAM_COUNT]) != opusstreamcount:
			return
		var first_frame = int(control_packet[TwoVoipPacket.HashRequestField.FIRST_FRAME])
		var frame_count = int(control_packet[TwoVoipPacket.HashRequestField.FRAME_COUNT])
		var hash = -1
		if audio_stream_playback_opus and first_frame >= episodefirstframenumber:
			hash = audio_stream_playback_opus.get_frame_hash(
					first_frame - playbackstartframenumber, frame_count)
		var response = TwoVoipPacket.make_hash_response(
				opusstreamcount, first_frame, frame_count, hash)
		hash_response_ready.emit(TwoVoipPacket.encode_control_packet(response))
	else:
		push_warning("Unknown TwoVoIP control packet type: %s" % packet_type)

func _receive_audio_packet_in_order(received: TwoVoipPacket.ReceivedPacket):
	var packet := received.audio
	var frame_count := received.frame_count
	source_packet_first_frame_time_usec = received.source_time_usec
	if not received.timing_observed and not _observe_audio_arrival(received):
		return
	if not ensure_episode_playback(opusframesize):
		return
	if not fabricated_start_draining \
			and frame_count >= initial_playout_lead_end_frame_count:
		mark_initial_playout_padding_aligned()
	if push_opus_packet(packet, lenchunkprefix, 0) >= 0:
		opusframecount += 1
		if timing_meter and not fabricated_start_draining:
			timing_meter.commit_packet_to_playout()


func receive_audio_packet_ordered(received: TwoVoipPacket.ReceivedPacket):
	if received.is_control:
		if received.kind == TwoVoipPacket.ReceivedPacketKind.START:
			if received.fabricated_start_confirmation:
				cached_stream_header = received.control.duplicate(true)
				fabricated_start_active = false
				if timing_meter:
					timing_meter.fabricated_start_confirmation_count += 1
					timing_meter.set_trigger("START RECOVERY: confirmed by late START")
				return
			cached_stream_header = received.control.duplicate(true)
			fabricated_start_active = received.fabricated_start
			fabricated_start_draining = fabricated_start_active
			fabricated_start_commit_pending = received.fabricated_run_has_audio
			if timing_meter and fabricated_start_active:
				timing_meter.fabricated_start_count += 1
		var result = _receive_audio_control_packet_in_order(
				received.control, received.arrival_time_usec)
		if fabricated_start_active:
			_set_diagnostic_trigger("START RECOVERY: %s" % received.fabricated_start_reason)
		return result
	if not inopusstream:
		if timing_meter:
			timing_meter._episode.dropped_packet_count += 1
			timing_meter.set_trigger("audio without START → drop")
		return
	if received.kind == TwoVoipPacket.ReceivedPacketKind.UNRESOLVED_AUDIO \
			and not received.resolve_audio(audio_packets_base64, lenchunkprefix,
				opusstreamcount, opusframecount):
		push_warning("Bad or wrong-episode TwoVoIP audio packet")
		return
	if _discard_initial_lead_packet(received):
		return
	if received.frame_count < opusframecount:
		if timing_meter:
			timing_meter._episode.dropped_packet_count += 1
			timing_meter.set_trigger("stale packet → drop")
		return
	if not received.timing_observed and not _observe_audio_arrival(received):
		return
	last_episode_packet_arrival_usec = Time.get_ticks_usec()
	while opusframecount < received.frame_count:
		if not _push_missing_frame(received.audio, (opusframecount == received.frame_count - 1)):
			return
		opusframecount += 1
	_receive_audio_packet_in_order(received)


func _finish_fabricated_start_drain():
	if not fabricated_start_draining:
		return
	fabricated_start_draining = false
	mark_initial_playout_padding_aligned()
	if timing_meter and fabricated_start_commit_pending:
		timing_meter.commit_packet_to_playout()
	fabricated_start_commit_pending = false


func _apply_packet_orderer_diagnostic():
	var counts: PackedInt32Array = packet_orderer.take_counts()
	var trigger: String = packet_orderer.take_diagnostic_trigger()
	if timing_meter:
		timing_meter._episode.dropped_packet_count += counts[0]
		timing_meter._episode.duplicate_packet_count += counts[1]
		timing_meter._episode.preheader_wrong_parity_discard_count += counts[2]
		if not trigger.is_empty():
			timing_meter.set_trigger(trigger)


func _update_packet_orderer_state():
	packet_orderer.update_receiver_state(inopusstream, opusstreamcount, opusframecount,
			audio_packets_base64, lenchunkprefix, cached_stream_header,
			audio_buffer_lag_time_target, source_clock_offset_estimate_usec,
			initial_wire_packets_to_skip, source_next_frame_count, fabricated_start_active)


func receive_audio_packet(packet, arrival_time_usec := 0):
	if audiostreamopus == null:
		return
	var received := TwoVoipPacket.ReceivedPacket.new(packet, arrival_time_usec)
	if not (packet_orderer and packet_orderer.enabled):
		return receive_audio_packet_ordered(received)
	_update_packet_orderer_state()
	var result = null
	if packet_orderer.in_order_or_push(received):
		result = receive_audio_packet_ordered(received)
		_update_packet_orderer_state()
	while packet_orderer.has_next_packet_order():
		var queued_result = receive_audio_packet_ordered(packet_orderer.next_packet_order())
		if queued_result != null:
			result = queued_result
		_update_packet_orderer_state()
	_apply_packet_orderer_diagnostic()
	_finish_fabricated_start_drain()
	return result

var playingrecording = false
func _physics_process(_delta):
	if inopusstream and last_episode_packet_arrival_usec != 0 \
			and Time.get_ticks_usec() - last_episode_packet_arrival_usec \
			>= roundi(missing_footer_timeout * 1000000.0):
		if audio_stream_playback_opus:
			audio_stream_playback_opus.finish_episode()
		if packet_orderer:
			packet_orderer.clear()
		inopusstream = false
		fabricated_start_active = false
		if timing_meter:
			timing_meter.missing_footer_timeout_count += 1
			timing_meter.set_trigger("missing END → episode timeout")
	if audio_stream_playback_opus == null:
		return
	if inopusstream and packet_orderer and packet_orderer.enabled and packet_orderer.has_pending() \
			and audio_stream_playback_opus.queue_length_frames() \
			<= opusframesize * 2:
		# A gap stays reorderable while PCM reserve exists. Only the playback
		# deadline turns it into an actual loss/source-gap decision.
		force_pending_packet_deadline()
	_account_playback_underflow()
	if not audio_stream_playback_opus.is_playing(): # could use the finished signal
		audio_stream_playback_opus = null
		return
	if timing_meter and not playingrecording:
		timing_meter._record_queue_minimum()


func replayrecording(_speedup, recordedheader, recordedopuspackets, recordedfooter, packetdropoption):
	playingrecording = true
	receive_audio_packet(TwoVoipPacket.encode_control_packet(recordedheader))
	
	for i in range(len(recordedopuspackets)):
		if audio_stream_playback_opus and recordedheader[TwoVoipPacket.HeaderField.OPUS_FRAME_SIZE] > audio_stream_playback_opus.available_space_frames():
			var tmm = audio_stream_playback_opus.queue_length_frames()*0.5/opus_sample_rate
			await get_tree().create_timer(tmm).timeout
		if packetdropoption == 1 and ((i%5) == 4):
			continue
		if packetdropoption == 2 and ((i%5) == 4 or (i%5) == 3):
			continue
		receive_audio_packet(recordedopuspackets[i])
	receive_audio_packet(TwoVoipPacket.encode_control_packet(recordedfooter))
	playingrecording = false

var sinewaveoutmode = false
func set_sinewave_out(toggled_on):
	sinewaveoutmode = toggled_on
	if audio_stream_playback_opus:
		audio_stream_playback_opus.set_sinewave_frames(opus_sample_rate/440 if toggled_on else 0, 0.05)
