# Hush

<img src="docs/hero.jpg" alt="A small black robot with tape over its mouth, holding a finger to its lips, next to a studio microphone">

A quiet macOS menu bar app that pauses whatever's playing while you dictate to an AI agent, and resumes it when you stop.

You're talking to Claude, ChatGPT, Gemini, or Antigravity with music or a video running. Hush sees the mic turn on, pauses playback right away, and picks it back up about a second after you finish. It only resumes what it paused, so anything you'd already stopped stays stopped.

No account, no network, nothing leaves your Mac.

<img src="docs/popover.png" alt="The Hush menu bar panel: a list of agent apps to watch and the players it pauses" width="300">

## Install

1. Download `Hush-1.0.1.zip` from Releases and unzip it.
2. Drag **Hush.app** into `/Applications` (or `~/Applications`).
3. Open Hush — a quiet monochrome robot icon appears in your menu bar (no Dock icon).

### First-run permissions

- **Chrome:** Turn on **View › Developer › Allow JavaScript from Apple Events** in Chrome. The first time Hush pauses a Chrome tab, macOS will ask whether Hush can control Google Chrome — click **OK**.
- **Music / Spotify:** The first time Hush pauses Apple Music or Spotify, macOS will ask once for Automation permission — click **OK**.
- **Microphone:** Hush does **not** request microphone access. It only reads macOS's Core Audio process state (macOS 14.2+) to see which app is using audio input.
- **Unsigned build note:** Until Hush is notarized with an Apple Developer ID, macOS Gatekeeper may ask you to right-click → **Open** (or allow it in **System Settings › Privacy & Security**) on first launch.

## What it pauses

- **Chrome tabs** — any playing `<video>` or `<audio>` (YouTube, YouTube Music, podcasts, etc.). Hush tries the tab that held media last time first so pausing lands quickly even with dozens of tabs open, then sweeps remaining awake tabs and skips sleeping tabs.
- **Music** — Apple Music app.
- **Spotify** — Spotify desktop app.

### Why explicit sources instead of "pause any audio"?

macOS has no public API to pause an arbitrary playing app. Third-party access to the private `MediaRemote` framework broke in macOS 15.4, and simulating the hardware Play/Pause media key starts Apple Music whenever nothing is playing. Listing explicit players keeps Hush predictable and safe.

## Which apps count as dictation

On first launch, Hush checks `/Applications` and `~/Applications` and pre-fills known agent apps you have installed (Claude, ChatGPT, Gemini, Antigravity, Cursor, and Chrome for web agents). Toggle any app on or off, hover a row to remove it, or click **+ Add app…** to pick any app from `/Applications`.

## Build from source

Requires macOS 14.2+ and Xcode Command Line Tools (`xcode-select --install` — full Xcode is not required):

```sh
make app       # builds and ad-hoc signs dist/Hush.app
make install   # copies dist/Hush.app to ~/Applications/Hush.app
make zip       # packages dist/Hush-1.0.1.zip
```

Logs live at `~/Library/Logs/hush.log`.

## Limits

- Chrome only among browsers for now (Safari, Arc, and Brave are next).
- Polling Core Audio four times a second is cheap, though not sub-frame instant.
- If an app holds the mic open continuously even when you aren't dictating, toggle that app off in **Agents**.

## Next

- Refine custom menu bar icon and app icon.
- Safari, Arc, and Brave tab support.
- Apple Developer signing & notarization (and optional Homebrew cask).
- Optional pause-any-app fallback if Apple ships a public Now Playing control API.

## License

MIT
