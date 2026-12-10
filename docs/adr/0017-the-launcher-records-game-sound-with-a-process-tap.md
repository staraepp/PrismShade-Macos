# ADR 0017: The launcher records game sound with a process tap

Status: accepted

Date: 2026-09-29

## Context

On 2026-09-29 the devs chose game audio as a recording toggle, with no microphone
(`docs/RECORDING-AND-EDITOR-PLAN.md`). The recorder in the game writes the picture and depth
(ADR 0016); the sound has to come from somewhere and line up with the frames on export.

macOS 14.2 added Core Audio process taps, which read one process's output as an input device.
Apple's article on Core Audio taps asks for `NSAudioCaptureUsageDescription` in the app's
Info.plist and says the system asks for permission the first time recording starts from an
aggregate device that holds a tap. Recording from inside Roblox would put that question, and
the permission, on RobloxPlayer, whose Info.plist is Roblox's. The launcher is PrismShade's own
app, stays in the menu bar while Roblox runs, and already starts Roblox (ADR 0004).

## Decision

- The launcher records the sound. `launcher/src-tauri/src/recording_audio.rs` watches the
  recordings folder's `.current` marker, woken by the recorder's notification and read again
  every second. For a clip whose `clip.json` asks for audio, it taps the `pid` it names.
- It acts only on a clip whose process is running and started before the clip's folder was
  made. A marker left by a Roblox that quit mid-recording, whose pid may belong to a newer
  process by now, is left alone, and the launch log says so.
- The tap (`audio_tap.rs`) is a private stereo mixdown of that one process, unmuted, read
  through a private aggregate device that holds the tap alone, so no microphone or other device
  is read. The device starts at once rather than waiting for the process's first sound. The
  tap functions are looked up when first used, so the launcher still opens on macOS 14.0 and
  14.1, where game sound is unavailable and says so.
- Sound goes to the clip's `audio.caf` as it arrives (`caf.rs`): 32-bit float in the tap's
  own rate and channels, the data size left open until the tap stops, so a file cut off by a
  crash plays to its last whole frame.
- `audio.json` beside it holds a state, a problem when there is one, the format, frames, peak
  and anchors. Anchors tie a sample frame to the host clock `frames.bin` uses: at the first
  buffer, once a second of sound, and wherever the device's sample time skips. It is written
  through a renamed sibling when the state changes and every two seconds while recording.
  States:

  ```text
  waiting      Roblox has not played any sound yet
  starting     the tap is being made; the first time, macOS asks for permission
  recording    sound is arriving
  complete     audio.caf is closed
  unavailable  this Mac cannot record another app's sound
  failed       no sound from here on; "problem" says why
  ```

  A clip that ends while waiting is marked failed, "Roblox did not play any sound while
  recording". While recording, five seconds of nothing but zero samples adds a caution, and
  a complete file with only zeros keeps one, since a tap macOS has not allowed may deliver
  silence rather than fail. That is an assumption the article does not settle.
- The game reads `audio.json` about once a second while recording and once more as the clip
  closes (`ps_clip_parse_audio`). The overlay shows the sound's state, the indicator says so
  when no sound is being recorded or the tap is still starting, and a clip saved without
  sound says "without game sound".
- If nobody answers macOS's question, `AudioDeviceStart` returns `MACH_RCV_TIMED_OUT` after
  about three minutes. The clip's sound then fails with a message pointing at System
  Settings, Privacy & Security.

## Consequences

- Game sound needs the PrismShade app running; a recording started while it is closed gets
  none, and the overlay says so after five seconds.
- Sound and picture are separate files aligned by host time. Export (T10) places sound by the
  anchors, so sound from before the first frame or after the last is dropped, and a late
  start leaves the start of the clip silent.
- The sound is RobloxPlayer's own output only, never the microphone or other apps.
- Readers treat `recording`, `waiting` and `starting` left in a finished clip as interrupted:
  the launcher or the Mac stopped before the sound was finished. `audio.caf` then plays to its
  last whole frame and the last anchors written.
- Not yet verified: that the tap hears Roblox, the permission question for the PrismShade app
  itself, what a denied tap delivers, and drift over ten minutes (R4).
