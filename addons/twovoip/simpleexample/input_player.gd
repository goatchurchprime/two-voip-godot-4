extends Control

@export var speech_mode := true
func _ready():
	# Wire up the optional controls and feedback from your UI
	$TwoVoipMic.init_voip_mic(false, $MicOnButton,
							  $InputOptionButton,
							  $PTTButton,
							  $VoxButton,
							  $EchoButton,
							  $DenoiseButton,
							  $AGCButton,
							  $FeedbackDisplay.material)

	# Set up the opus compression library
	var conditioner_backend = 1
	$AGCButton.button_pressed = speech_mode
	$DenoiseButton.button_pressed = speech_mode
	$TwoVoipMic.set_opus_values(48000, 20, 1 if speech_mode else 2, 12000, 5, true, -1, conditioner_backend)

	$TwoVoipMic.set_vox_threshhold(0.02)

func _on_feedback_display_gui_input(event):
	if event is InputEventMouseButton and event.pressed:
		$TwoVoipMic.set_vox_threshhold(event.position.x/$FeedbackDisplay.size.x)


func _on_h_slider_man_gain_value_changed(value):
	$TwoVoipMic.set_gain(value)
