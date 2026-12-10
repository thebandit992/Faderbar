# Contributing to Faderbar

Thanks for helping out.

## Reporting a bug

Please include:

- your macOS version and Mac model
- the output device you were using (built-in speakers, AirPods, an audio interface …)
- the app whose volume misbehaved
- what you expected and what happened instead

## Making a change

1. Fork the repository and create a branch.
2. Run `swift test` and `Scripts/build-app.sh`; both must pass without warnings.
3. If you touched anything under `Sources/Faderbar/Audio`, run the self-test from the
   README and listen for clicks, dropouts and echo with real apps.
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
- Keep the project free of third-party dependencies.
