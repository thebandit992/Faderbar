# Contributing to Faderbar

Issues and pull requests are welcome.

## Build and test

```bash
swift test                           # unit tests for the audio callback
Scripts/build-app.sh                 # build/Faderbar.app, ad-hoc signed
CONFIG=debug Scripts/build-app.sh    # debug build
UNIVERSAL=1 Scripts/build-app.sh     # Apple silicon and Intel
swift Scripts/make-icon.swift        # regenerate the icon
Scripts/make-demo.sh                 # regenerate the README animations (needs gifski)
```

A locally built app is ad-hoc signed, and macOS ties the audio permission to the exact
build, so it asks again after every rebuild. Sign with your own certificate to avoid
that: `SIGN_IDENTITY="Developer ID Application: …" Scripts/build-app.sh`.

## Diagnostics

Two checks run without the menu bar:

```bash
# Plays a short sound twice, taps it and checks that a gain of 0.25 measures as 0.25.
open -n build/Faderbar.app --args --selftest /tmp/faderbar-selftest.log

# Renders the mixer to a PNG and writes the app list next to it.
open -n build/Faderbar.app --args --snapshot /tmp/faderbar.png
```

Launch both with `open`, as shown. macOS grants the audio permission to the app that
is responsible for a process. If you run the binary inside the bundle from a shell,
that is your terminal, and the self-test fails with `permission not granted`.

## Making a change

1. Fork the repository and create a branch.
2. Run `swift test` and `Scripts/build-app.sh`. Both must pass without warnings.
3. If you touched `Sources/Faderbar/Audio`, run the self-test and listen for clicks,
   dropouts and echo with real apps.
4. Open a pull request that says what changed and how you tested it.

## Guidelines

- **The audio callback is realtime code.** `ProcessTap.render` must not allocate,
  lock, log, or call into Objective-C or the Swift runtime. Share state with it
  through atomics only.
- **Fail safe.** No code path may leave an app muted. If a tap cannot be created,
  the app must keep playing at full volume.
- **Follow the platform.** Use system controls, SF Symbols, system colours and
  standard spacing. If macOS already has a pattern for something, use it.
- **Localize.** User-facing text goes through `Text("…")` or `String(localized:)`
  and gets an entry in `Resources/de.lproj/Localizable.strings`.
- **No dependencies.** Keep the project free of third-party packages.

[How it works](docs/how-it-works.md) explains the design.
