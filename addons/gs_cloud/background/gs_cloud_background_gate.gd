class_name GSCloudBackgroundGate
extends RefCounted

## The pure decisions of the background job: what a live match does to it, and what a metered connection does. No state, so a table test covers them.

const RUN := "run"
const PAUSE := "pause"
const THROTTLE := "throttle"
const ASK := "ask"
const STOP := "stop"


## [param while_playing] is `background_while_playing` (pause | throttle | full). Returns RUN, PAUSE or THROTTLE.
static func play_action(while_playing: String, playing: bool) -> String:
	if not playing:
		return RUN
	match while_playing:
		"full":
			return RUN
		"throttle":
			return THROTTLE
	return PAUSE


## [param setting] is `metered` (ask | never | always); [param answer] the player's answer for this run: -1 none, 0 no, 1 yes.
## Returns RUN, STOP (do not download on this connection) or ASK (the player has not said).
static func metered_action(setting: String, is_metered: bool, answer: int) -> String:
	if not is_metered or setting == "always":
		return RUN
	if setting == "never":
		return STOP
	if answer == 1:
		return RUN
	return STOP if answer == 0 else ASK


## The rate while a match is live and the mode is throttle: [param play_rate] (0 = the cap itself), never above a set [param cap].
static func throttled_rate(cap: int, play_rate: int) -> int:
	if play_rate <= 0:
		return cap
	return play_rate if cap <= 0 else mini(cap, play_rate)
