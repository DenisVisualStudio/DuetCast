<p align="center">
  <img src="docs/images/icon.png" width="128" height="128" alt="DuetCast icon">
</p>

<h1 align="center">DuetCast</h1>

<p align="center">
  <b>Play the same music on two Macs, in sync.</b><br>
  Pick a music app on one Mac, click Connect on both, and they play together. No account, no server, no volume changes.
</p>

<p align="center">
  <a href="https://github.com/DenisVisualStudio/DuetCast/releases/latest"><img src="https://img.shields.io/github/v/release/DenisVisualStudio/DuetCast?label=download&color=0a84ff" alt="Download"></a>
  <img src="https://img.shields.io/badge/macOS-14.4%2B-black" alt="macOS 14.4+">
  <img src="https://img.shields.io/badge/Apple%20silicon-only-black" alt="Apple silicon only">
  <img src="https://img.shields.io/badge/price-free-brightgreen" alt="Free">
  <a href="LICENSE"><img src="https://img.shields.io/github/license/DenisVisualStudio/DuetCast" alt="MIT License"></a>
</p>

<p align="center">
  English · <a href="README.zh-CN.md">简体中文</a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/hero-dark.png">
    <img src="docs/images/hero-light.png" alt="DuetCast on two Macs, both in sync">
  </picture>
</p>

## Features

- **Two clicks to connect.** Click Connect on both Macs. If more than one Mac is found, you choose.
- **Works with the app you already use.** Spotify, Apple Music, TIDAL, a browser or any other running app. Only that app is shared, and the second Mac doesn't need it installed.
- **Your volume stays yours.** DuetCast never touches the system volume or the music app's volume.
- **Uncompressed audio.** 32-bit float at the source's own sample rate.
- **Control from either Mac.** Play, pause and skip in Spotify and Apple Music, or play a copied Spotify track link.
- **Reconnects by itself** when the network drops.
- **Adjustable.** Pairing code, time limits, delay, drift correction and a per-Mac Sync slider.

## Install

1. Download `DuetCast.dmg` from the [latest release](https://github.com/DenisVisualStudio/DuetCast/releases/latest). It is signed with Developer ID and notarized by Apple.
2. Drag **DuetCast** into Applications **on both Macs**, and use the same version on each.
3. Put both Macs on the same local network and open DuetCast.

Requires macOS 14.4 or later on Apple silicon.

## Use

1. On the Mac that is playing music, choose the app.
2. Click **Connect** on both Macs.
3. If one speaker still sounds early or late, move the **Sync** slider on that Mac.

macOS asks for these permissions the first time:

| Permission | Why |
|---|---|
| Local Network | Find the other Mac and send audio to it |
| System Audio Recording | Capture the app you chose |
| Automation | Play, pause and skip in Spotify or Apple Music |

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/settings-dark.png">
    <img src="docs/images/settings-light.png" width="440" alt="DuetCast settings">
  </picture>
</p>

## How it stays in sync

- **Every chunk of audio carries a play time.** It is the hardware capture time plus a short buffer. Both Macs wait for that moment, including the one the music comes from.
- **The two clocks are compared ten times a second** over UDP, so the listener can convert that play time to its own clock.
- **Output latency is subtracted** on each Mac, using what its audio device reports.
- **Drift is corrected gently** by changing playback speed by at most 0.4%.
- **The buffer sizes itself.** It grows as soon as audio arrives late and shrinks slowly when there is room to spare.

## Privacy

Audio goes directly from one Mac to the other over your local network, encrypted. There is no server, analytics or account.

**Confirm pairing code is off by default**, so while DuetCast is searching, another copy on the same network can connect to it. Turn the code on in Settings if you share the network, and use DuetCast only on networks you trust.

## Known limits

- Two Macs at a time.
- Sync was measured with two copies running on one Mac: they stayed within 0.5 ms, with a buffer of about 40 ms. Timing between two Macs over Wi-Fi has not been measured yet, and the buffer there may be larger.
- Bluetooth speakers, switching outputs while playing, and sleep/wake have not been fully tested. Some Bluetooth speakers report the wrong latency, so use the Sync slider.
- Reports from real setups are very welcome in [Issues](https://github.com/DenisVisualStudio/DuetCast/issues).

## Build from source

```bash
brew install xcodegen
git clone https://github.com/DenisVisualStudio/DuetCast.git
cd DuetCast
SIGN_ID="Apple Development" zsh build.sh ./build
```

`SIGN_ID` is any code signing identity in your keychain. To open the project in Xcode, run `xcodegen generate` and set your own team.

Code comments are in Chinese. Checks for the audio format, clock and command validation are in [`Tests/Check.swift`](Tests/Check.swift).

## About

Made by an independent designer and photographer in Toronto. The code was written mostly with AI (Claude).

DuetCast is not affiliated with Apple, Spotify or any other music service.

[MIT License](LICENSE)
