# How Faderbar works

macOS 14.2 added **process taps** to Core Audio: a way to read the audio of chosen
processes and, optionally, to silence their direct output. Faderbar builds on that and
needs no driver, kernel extension or virtual audio device.

## The signal path

For every app with a custom volume, Faderbar:

1. Finds the app's audio processes. Browsers and many other apps play audio from
   helper processes, so each process is traced back to the app that owns it.
2. Creates a process tap on those processes with `CATapMuted`, which silences their
   direct output.
3. Wraps the tap and the current output device in a private aggregate device.
4. Runs an IO callback on that device which copies the tapped audio to the output,
   multiplied by the app's gain. Gain changes are ramped, so they never click.

## When audio passes through Faderbar

| App state | What Faderbar does |
| --- | --- |
| 100 %, mixer closed | Nothing. The app plays directly. |
| 100 %, mixer open | A read-only tap (`CATapUnmuted`) feeds the level meter. |
| Custom volume | The app is muted at the source and played back at the chosen gain. |
| Muted | The app is muted at the source. No audio is processed. |

An app you move back to 100 % stays routed through Faderbar until the window closes,
so dragging a slider through 100 % never interrupts the sound. The callback runs while
an app plays and for 30 seconds after, which keeps most sound starts intact.

Above 100 % a peak limiter holds the output at full scale: instant attack, 30 ms hold,
150 ms release, both channels linked. It only runs while the gain is above 1.

When an app with a custom volume starts another process, the running tap is handed
the new process list in place. If the system refuses, the tap is rebuilt.

## Failing safe

The taps belong to the Faderbar process. When it quits or crashes, macOS removes them
and every app plays at full volume again. If Faderbar cannot play an app back, for
example because the output device has an unexpected layout, it releases the app and
shows a warning next to it instead of leaving it silent.

## Realtime code

The IO callback is lock-free and allocation-free and shares state with the UI through
atomics only. See [`ProcessTap.swift`](../Sources/Faderbar/Audio/ProcessTap.swift).
The unit tests feed it synthetic buffers in every layout it has to handle.

## Private API

Three functions are not in the public SDK and are looked up at runtime:

- `TCCAccessPreflight` and `TCCAccessRequest` read the System Audio Recording
  permission and show its prompt. Without them Faderbar cannot show the permission state.
- `responsibility_get_pid_responsible_for_pid` matches helper processes to their app.
  Without it Faderbar walks the process tree with public APIs.

## Source layout

| Path | Contents |
| --- | --- |
| `Sources/Faderbar/Audio` | Core Audio: taps, process list, devices, permission |
| `Sources/Faderbar/Model` | Observable app state and persistence |
| `Sources/Faderbar/UI` | SwiftUI views |
| `Tests` | Unit tests for the audio callback |
| `Scripts` | Build script, icon generator, demo generator |
