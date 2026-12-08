# Hush

Pauses whatever's playing while you dictate to an AI agent, and picks it back up when you stop.

You're talking to Claude, ChatGPT or Gemini with music or a video going. Hush notices the mic turn on, pauses the media, and resumes it about a second after you finish. It only resumes what it paused, so a video you'd already stopped stays stopped.

A tiny command-line tool for macOS. No account, no network, nothing leaves your Mac.

## What it pauses

- Video and audio playing in Google Chrome tabs (YouTube, podcasts, anything with a `<video>` or `<audio>` element)
- Music
- Spotify (the app)

## Requirements

- macOS 14.2 or later (that's when macOS started reporting which apps are using the mic)
- Xcode Command Line Tools, for `swiftc` (`xcode-select --install`)
- For Chrome: **View › Developer › Allow JavaScript from Apple Events**

## Install

```sh
git clone https://github.com/<you>/hush.git
cd hush
./install.sh
```

This builds Hush, copies it to `~/.local/bin/hush`, and starts it at login. The first time it pauses something, macOS asks whether Hush can control Chrome, Music or Spotify. Click OK.

To remove it: `./uninstall.sh`

## Which apps count as dictation

Hush acts when a **trigger app** starts using the microphone. Out of the box the triggers are Chrome, ChatGPT and Claude. Pick your own by passing bundle ID prefixes:

```sh
./install.sh --trigger com.google.Chrome --trigger com.openai.chat
```

To find an app's bundle ID, run `hush -v`, start dictating, and watch the `mic users:` line.

## Options

```
hush [-v] [--trigger <bundle id prefix>]... [--grace <seconds>]

  -v, --verbose   log what it sees and does
  --trigger       an app whose mic use means "I'm dictating" (repeatable)
  --grace         seconds to wait after the mic turns off before resuming (default 1.2)
```

The log lives at `~/Library/Logs/hush.log`.

## How it works

Four times a second, Hush asks Core Audio which processes are using audio input. When a trigger app shows up, it pauses media and notes exactly what it paused: Chrome elements get a `data-hush` mark, and Music or Spotify go on a list. When the trigger app lets go of the mic, Hush waits for the grace period, so a short pause mid-sentence doesn't restart your music, then resumes only what it paused.

It's about 150 lines of Swift in one file: [`Sources/hush.swift`](Sources/hush.swift).

## Limits

- Only Chrome among browsers, for now. Safari, Arc and others are welcome as PRs.
- Polling, not events. Four checks a second is cheap but not instant.
- A trigger app that holds the mic open all the time (some do) will keep things paused. Leave that app out of your triggers.

## Next

A menu bar version: on and off, add an agent from a list of running apps, and a short recent-activity view.

## License

MIT
