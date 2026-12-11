<p align="center">
  <img src="docs/icon.png" width="112" height="112" alt="">
</p>

<h1 align="center">Faderbar</h1>

<p align="center">
  <b>A volume slider for every app, in the Mac menu bar.</b>
</p>

<p align="center">
  <a href="https://github.com/thebandit992/Faderbar/actions/workflows/ci.yml"><img src="https://github.com/thebandit992/Faderbar/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <img src="https://img.shields.io/badge/macOS-15%2B-blue" alt="macOS 15 or later">
  <img src="https://img.shields.io/badge/Swift-6-orange" alt="Swift 6">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-green" alt="MIT license"></a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/demo-dark.gif">
    <img src="docs/demo-light.gif" width="392" alt="Faderbar turning Music down, muting Safari and switching the output to AirPods">
  </picture>
</p>

## Features

- **Per-app volume and mute.** Turn the music down and keep the call loud.
- **Boost quiet apps.** Optionally go up to 200 %, with a limiter that prevents clipping.
- **Live level meters.** See which app is making noise.
- **Output switching.** Pick the output device and set the system volume in the same window.
- **Native.** Looks and behaves like the system's Sound menu, in English and German.
- **No driver.** Uses Apple's own process taps. When Faderbar quits, every app plays at full volume again.

## Install

Faderbar needs macOS 15 or later. There is no download yet, so build it with Xcode 16 or later installed:

```bash
git clone https://github.com/thebandit992/Faderbar.git
```

```bash
cd Faderbar && Scripts/build-app.sh && open build/Faderbar.app
```

Move `build/Faderbar.app` to your Applications folder to keep it.

## Use

Click the sliders icon in the menu bar, then **Allow Access…** the first time. macOS asks whether Faderbar may record system audio; it needs that to play an app back at a different volume.

- Drag a slider to change an app's volume. Click the speaker to mute it.
- Right-click an app to reset it.
- The **⋯** menu has **Reset All Volumes**, **Allow Volume Above 100%** and **Open at Login**.

## Privacy

Faderbar never records, stores or sends audio. It makes no network connections and collects no data.

## Limitations

- Surround and Spatial Audio from an app with a custom volume play in stereo.
- An app with a custom volume plays on the system's output device, even if the app chose another one.
- After half a minute of silence, the very start of an app's next sound can be lost.
- A helper process that an app starts later can play at full volume for a split second.
- Not yet tested with USB headsets, audio interfaces or multichannel outputs.
- Not for the Mac App Store, because it reads the permission state through a private system framework.

## More

- [How it works](docs/how-it-works.md)
- [Contributing and development](CONTRIBUTING.md)
- [Changelog](CHANGELOG.md)

## License

[MIT](LICENSE)
