<p align="center">
  <img src="docs/icon.png" width="128" height="128" alt="Faderbar icon">
</p>

<h1 align="center">Faderbar</h1>

<p align="center">
  A volume mixer for the Mac menu bar. Set the volume of every app separately.
</p>

---

macOS has one volume slider for everything. Faderbar adds one for each app, in a
menu bar window that looks and behaves like the system's own Sound menu.

- **Per-app volume and mute.** Turn the game down and keep the call loud.
- **Live level meters.** See at a glance which app is making noise.
- **Output device switching** and the system volume, in the same window.
- **Remembers your settings** for each app between launches.
- **No driver, no kernel extension, no virtual audio device.** Faderbar uses the
  process tap API that Apple added to Core Audio in macOS 14.2.
- **Designed to fail safe.** The taps belong to the Faderbar process, so when it
  quits macOS removes them and every app plays at full volume again.
- English and German.

## Requirements

- macOS 15 (Sequoia) or later. Developed and tested on macOS 27.
- To build: a Swift 6 toolchain. Built and tested with Xcode 27.

## Install

There are no notarized downloads yet, so build it yourself. It takes about a minute:

```bash
# in a clone of this repository
Scripts/build-app.sh
open build/Faderbar.app
```

Move `build/Faderbar.app` to `/Applications` if you want to keep it.

The first time you open the mixer, click **Allow Access…**. macOS then asks whether
Faderbar may record system audio. Faderbar needs this permission to read each app's audio stream so that it can
play it back at a different volume. You can change it later under **System Settings
› Privacy & Security › Screen & System Audio Recording › System Audio Recording Only**.

> **Note**
> A locally built app is ad-hoc signed. macOS ties the audio permission to the exact
> build, so it asks again after every rebuild. Sign with your own Developer ID
> (`SIGN_IDENTITY="Developer ID Application: …" Scripts/build-app.sh`) to avoid that.

## Usage

Click the sliders icon in the menu bar.

- Drag a slider to change an app's volume. Click the speaker to mute it.
- Right-click an app to reset its volume.
- Pick an output device under **Output**.
- The **⋯** menu has **Reset All Volumes**, **Open at Login**, **About Faderbar** and
  **Quit**.

Apps appear while they play audio, and stay listed while they have a custom volume.

## How it works

For every app with a custom volume, Faderbar:

1. Finds the app's audio processes. Browsers and many other apps play audio from
   helper processes, so each process is traced back to the app that owns it.
2. Creates a Core Audio **process tap** on those processes with `CATapMuted`, which
   silences their direct output.
3. Wraps the tap and the current output device in a private **aggregate device**.
4. Runs an IO callback on that device which copies the tapped audio to the output,
   multiplied by the app's gain. Gain changes are ramped so they never click.

Apps at 100 % play directly, without passing through Faderbar. While the mixer window
is open they get a read-only tap (`CATapUnmuted`) that only feeds the level meter. An
app you move back to 100 % stays routed through Faderbar until the window closes, so
dragging a slider through 100 % never interrupts the sound.

A muted app needs no playback at all, so Faderbar does no audio work for it. For other
apps the callback runs while the app plays and for a few seconds after, which keeps
the start of the next sound from being lost.

The realtime callback is lock-free and allocation-free; it shares state with the UI
through atomics only. See [`ProcessTap.swift`](Sources/Faderbar/Audio/ProcessTap.swift).

| Path | Contents |
| --- | --- |
| `Sources/Faderbar/Audio` | Core Audio: taps, process list, devices, permission |
| `Sources/Faderbar/Model` | Observable app state and persistence |
| `Sources/Faderbar/UI` | SwiftUI views |
| `Tests` | Unit tests that feed the audio callback synthetic buffers |
| `Scripts` | App bundle build script and icon generator |

## Privacy

Faderbar never records, stores or transmits audio. Samples are scaled in memory and
handed straight back to the output device. The app makes no network connections and
collects no data.

## Known limitations

- Audio that passes through Faderbar is mixed down to stereo. Surround and Spatial
  Audio content from an app with a custom volume plays in stereo.
- When an app with a custom volume starts playing after more than a few seconds of
  silence, the first fraction of a second of that sound can be lost.
- When an app with a custom volume starts a new helper process, that process can play
  at full volume for a split second until Faderbar has picked it up.
- An app with a custom volume is played on the system's default output device, even
  if the app itself was set to play somewhere else.
- Not yet tested with devices that combine input and output (USB headsets, audio
  interfaces) or with multichannel outputs. Reports are welcome.
- Volume cannot be raised above 100 %.
- Faderbar calls three functions that are not in the public SDK: `TCCAccessPreflight`
  and `TCCAccessRequest` from the private TCC framework, to read the System Audio
  Recording permission and to show its prompt, and
  `responsibility_get_pid_responsible_for_pid`, to match helper processes to their
  app. All three are looked up at runtime. Without the helper lookup Faderbar walks the
  process tree with public APIs; without the TCC framework it cannot show the
  permission state. These calls rule out the Mac App Store.

## Development

```bash
swift build                                       # compile
swift test                                        # unit tests for the audio callback
Scripts/build-app.sh                              # build/Faderbar.app
CONFIG=debug Scripts/build-app.sh                 # debug build
swift Scripts/make-icon.swift                     # regenerate the icon
```

Two diagnostics run without the menu bar and are handy when changing the audio code:

```bash
# Plays a short system sound twice (audibly), taps it and checks that a gain of
# 0.25 measures as 0.25. Exits with a non-zero status on failure.
# Asks for the audio permission first if it has not been granted yet.
open -n build/Faderbar.app --args --selftest /tmp/faderbar-selftest.log

# Renders the mixer to a PNG and writes the app list next to it.
# Uses a throwaway store, so saved volumes are neither read nor changed.
open -n build/Faderbar.app --args --snapshot /tmp/faderbar.png
```

Both must be launched with `open`, as shown. macOS ties the audio permission to
the app that is responsible for the process: started with `open`, that is
Faderbar; if you run `build/Faderbar.app/Contents/MacOS/Faderbar` directly from
a shell, it is your terminal, and the self-test fails with
`permission not granted` even though Faderbar itself is allowed.

## Contributing

Issues and pull requests are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md).

## License

[MIT](LICENSE)
