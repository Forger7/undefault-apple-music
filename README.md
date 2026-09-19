# undefault-apple-music

Stop the macOS play/pause key from launching Music.app.

When no app is registered as *Now Playing*, macOS falls back to opening Music.app —
on a keyboard's play key, on Bluetooth headphone controls, on anything that sends the
play media key. There is no setting for that fallback.

This swallows the key **only in that case**. Optionally it opens an app of your choice
instead. Normal play/pause is untouched, and Apple Music is never blocked — it just
stops being the fallback.

```
$ undefault-apple-music --pick          # choose your player, once
$ undefault-apple-music --none          # or: just do nothing
```

## Why a dedicated tool

Key remappers can't do this. macOS delivers media keys as `NSSystemDefined` events,
which is a different stream from the `CGEvent` keycodes that remappers tap — so to
them the play key does not exist.

A non-listen-only `CGEventTap` on `NSSystemDefined` *can* see those keys and swallow
them, which is all this does.

The usual workaround is [noTunes](https://github.com/tombonez/noTunes), which blocks
Music.app from launching at all. That also blocks it when you deliberately open it.
This tool only intervenes on the media key.

## Install

```sh
brew install forger7/tap/undefault-apple-music
```

Or build from source (needs the Swift toolchain from Xcode Command Line Tools):

```sh
swift build --configuration release
cp .build/release/undefault-apple-music /usr/local/bin/
```

Requires [`media-control`](https://github.com/ungive/media-control), used to read the
Now Playing state:

```sh
brew install media-control
```

## Usage

```
undefault-apple-music                 run (uses the saved setting)
undefault-apple-music <app.app>       run, opening this app instead
undefault-apple-music --pick          choose an app in a picker, save it, exit
undefault-apple-music --none          do nothing when nothing is playing
undefault-apple-music --show          print the current setting
```

The setting is read from, in order: the command-line argument, `$PLAYPAUSE_APP`, then
`~/.config/undefault-apple-music/app`. The default is `none`.

## Run it at login

```xml
<!-- ~/Library/LaunchAgents/com.example.undefault-apple-music.plist -->
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>            <string>com.example.undefault-apple-music</string>
  <key>ProgramArguments</key> <array>
    <string>/opt/homebrew/bin/undefault-apple-music</string>
  </array>
  <key>RunAtLoad</key>        <true/>
  <key>KeepAlive</key>        <true/>
  <key>StandardOutPath</key>  <string>/tmp/undefault-apple-music.log</string>
  <key>StandardErrorPath</key><string>/tmp/undefault-apple-music.log</string>
</dict>
</plist>
```

```sh
launchctl bootstrap gui/$UID ~/Library/LaunchAgents/com.example.undefault-apple-music.plist
```

## nix-darwin

```nix
homebrew.taps  = [ "forger7/tap" ];
homebrew.brews = [ "forger7/tap/undefault-apple-music" ];

launchd.user.agents.undefault-apple-music = {
  # Open an app of your choice when nothing is playing:
  command = "/opt/homebrew/bin/undefault-apple-music \"/Applications/Spotify.app\"";

  # ...or do nothing at all, leaving the key inert in that case:
  # command = "/opt/homebrew/bin/undefault-apple-music";

  serviceConfig = {
    KeepAlive = true;
    RunAtLoad = true;
    StandardOutPath  = "/Users/YOU/Library/Logs/undefault-apple-music.log";
    StandardErrorPath = "/Users/YOU/Library/Logs/undefault-apple-music.log";
  };
};
```

Passing the app as an argument keeps the choice declarative; `--pick` would store it
in `~/.config` instead, outside nix's view.

## Accessibility permission

Creating an event tap needs Accessibility. On first run it asks, then exits so launchd
can restart it — `AXIsProcessTrusted()` caches its answer for the life of the process,
so a running process never notices a grant.

**After any upgrade or rebuild, the permission stops working.** macOS keys it to the
binary's code hash, so a new build is a different program to it, while the old row
stays in the list looking enabled. Toggling it off and on does not help:

1. System Settings → Privacy & Security → Accessibility
2. Select `undefault-apple-music`, click **−**
3. Wait ~10s; it retries, and macOS re-registers it against the new binary

## How it decides

A long-running `media-control stream` tracks Now Playing, so the tap callback only
reads a cached value — doing the lookup inline would block the event stream and macOS
would disable the tap.

"Is something playing" means **a registered client whose process is still alive**, not
the `playing` flag. Apps register while paused, and at least one (Firefox) registers
while playing nothing at all — keying off `playing` would swallow presses that should
have been passed through.

The tap re-enables itself if macOS disables it, and the stream is restarted if it dies.

---

Written with Claude.
