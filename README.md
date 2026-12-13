# Just Aloud

<p align="center">
  <img src="Design/Icon/Previews/icon-composer-Default.png" alt="Just Aloud app icon" width="180">
</p>

Just Aloud is a native macOS menu-bar app that reads selected text with
ElevenLabs or optional local Kokoro TTS, with familiar playback controls and a
private multi-voice library.

> **Independent and unofficial.** Just Aloud is based on
> [Speak11](https://github.com/smcantab/speak11), originally created by Stefano
> Martiniani. It is maintained by Kian Konrad Tajbakhsh and is not affiliated
> with or endorsed by Speak11 or ElevenLabs.

| Dark appearance | Light appearance |
|---|---|
| ![Just Aloud main menu in dark appearance](Documentation/Screenshots/menu-dark.png) | ![Just Aloud main menu in light appearance](Documentation/Screenshots/menu-light.png) |

| Welcome in dark appearance | Welcome in light appearance |
|---|---|
| ![Just Aloud welcome screen in dark appearance](Documentation/Screenshots/welcome-dark.png) | ![Just Aloud welcome screen in light appearance](Documentation/Screenshots/welcome-light.png) |

## Set up with your AI agent

**[Copy the setup prompt into your agent's chat](SETUP-PROMPT.md).** No placeholders
need editing. Use an agent with access to your Mac; it will check compatibility,
download and verify the installer, preserve existing settings, and guide any
permissions or configuration you need to complete yourself.

## Features

- Streams ElevenLabs audio into playback as it arrives, while the request is still running
- Pause and resume without losing position, including the keyboard play/pause key
- Skip backward or forward 10 seconds and stop playback
- Download the complete generated recording as a WAV, without regenerating
  speech or spending additional synthesis credits
- Sentence-pause slider from 0–5 seconds, with exact millisecond entry
- Pitch-preserving playback speed from 0.7× to 3×
- Menu-bar animation only while audio is actually audible
- Paste, save, name, select, copy, and remove multiple custom voice IDs
- Unified preset/custom voice selector that stays open while comparing voices
- ElevenLabs cloud synthesis or optional local Kokoro synthesis on Apple Silicon
- Original adaptive macOS icon and separate monochrome menu-bar template
- Safe opt-in migration from Speak11 without removing the original installation
- Native first-launch welcome and setup screen, reopenable from the app menu
- Native Open at Login control under Settings, with macOS approval-state feedback

### Streaming playback

ElevenLabs playback starts from the first usable audio samples, without waiting
for the whole sentence to download. The selected voice, model, and delivery
settings stay the same. Network and synthesis time still precede the first audio.
Pause/resume, pitch-preserving playback speed, sentence pauses, media keys, and
Right Shift controls remain available. Seeking is limited to audio already
received. If a network stall empties the audio buffer, playback waits and resumes
when more audio arrives. Changing voice or speed restarts the current sentence so
unread words cannot be skipped while the full duration is still unknown.

The complete received audio is retained privately for WAV export. Failed or
cancelled streams do not replace the previous complete recording. Streaming uses
24 kHz mono PCM; local synthesis and the narration connector retain their existing
paths. An older audio helper falls back to buffered playback.

### Download a recording

Use the download arrow to the right of the playback controls. It saves a WAV
to Downloads, preserving the recorded playback speed and sentence pauses.
If generation is still running, the download waits for the full recording.
Manual pauses, seeking, and replaying are not added to the exported audio.
An interrupted or failed generation does not replace the previous complete
recording. You can listen first and download afterward, until you quit the app.

### Menu layout

Playback controls stay at the top, followed by Voice, Speed, and Sentence Pause.
Credit usage remains visible directly above **Settings**, for example:
`Credits: 12,450 / 30,000 used · 41.5%`. It displays used credits, not the
remaining balance, and calculates the percentage from the reported allowance.
Large balances use compact values such as `5.41M / 33.10M` to preserve the
menu's original width. Hover over the row for exact numbers; VoiceOver also reads
the exact balance. The percentage always uses the full, unrounded values.
The last successful balance is cached for the app session and shown immediately
when reopening the menu. A background refresh runs on each open and after speech
generation finishes. Failed refreshes retain that balance with a **stale** label;
without a balance, the row says **Credits unavailable**. A missing or zero
allowance shows **N/A** for the percentage.

Usage refreshes only read ElevenLabs'
[subscription endpoint](https://elevenlabs.io/docs/api-reference/user/subscription/get/).
They never generate speech or make additional TTS requests. The ElevenLabs
balance remains accessible even when the local speech engine is selected.

**Settings** contains Speech Engine, Model, Stability, Similarity, API Key,
and Open at Login, without an extra advanced-settings submenu.
ElevenLabs-only settings are hidden when using the local engine.

**AI Connector** in Settings explains how local AI assistants can search voices,
create narration and previews, save delivery presets, track/cancel jobs, and
export completed WAV audio. Install the optional connector from the app and copy
its stdio setup instructions. Python 3.9+ is required; a developer checkout and
Xcode are not required for a bundled app. See [connector setup and limits](agent/README.md).
The connector is included in the 1.1.0 release.

Existing Style and Speaker Boost preferences are preserved even though they
no longer have main-menu controls. Unsupported model options are not sent.

## Requirements

- macOS 13 Ventura or later
- Universal app for Apple Silicon and Intel; local runtime validation was
  performed on Apple Silicon
- Apple Silicon for optional local Kokoro TTS
- An ElevenLabs API key for cloud synthesis
- Accessibility permission for Right Shift taps and the global `⌥⇧/` shortcut

## Install

### Direct download

Download [Just-Aloud-1.1.0.dmg](https://github.com/Kian-hdr/just-aloud/releases/download/just-aloud-v1.1.0/Just-Aloud-1.1.0.dmg),
open the disk image, and drag **Just Aloud.app** onto **Applications**.
Eject the disk image and open Just Aloud from Applications. No Homebrew or
installation script is required. Releases are signed with Kian
Konrad Tajbakhsh's Developer ID certificate and notarized by Apple.

For a local source build:

```bash
./scripts/build.sh
open "build/Just Aloud.app"
```

For the interactive source installer, double-click `install.command` or run:

```bash
./install.command
```

### Homebrew installation

```bash
brew tap Kian-hdr/tap
brew install --cask just-aloud
```

Homebrew installs the same signed and notarized application published on the
GitHub release.

## ElevenLabs setup

1. Create an API key in your ElevenLabs account with Text-to-Speech and User
   Read access.
2. Open the Just Aloud menu and choose **Settings → API Key…**. The key is stored in macOS
   Keychain, not in the config file.
3. Choose **Voice → Add Custom Voice ID…** and paste a voice ID.
4. Just Aloud fetches the voice name and stores the name and ID locally.

## Accessibility setup

On first launch, choose **Enable…** in Welcome & Setup and allow Just Aloud in
**System Settings → Privacy & Security → Accessibility**. This permission is
used for Right Shift playback taps and reading selected text with `⌥⇧/`. You
can reopen the guidance from **Just Aloud → Welcome & Setup…**.

The upstream preset voice IDs are part of Speak11's public stable source. Custom
voice IDs are personal data and are never included in this repository.

## Playback

Select text in any app and double-tap **Right Shift** to start reading. During
an active Just Aloud speech session, tap Right Shift once to pause and again to
resume from the same position. **Hold Right Shift for half a second** to read
while held; release to stop the reading started by that hold. If a session
already exists, holding resumes it and releasing pauses it without losing its
position. These gestures control Just Aloud only. Tap briefly
(release within 350 ms), with both releases within 400 ms to start. Shift with
another key, modifier, mouse click, or scrolling retains normal behavior and
cancels the gesture. Right Option/AltGr no longer triggers speech.

The existing `⌥⇧/` read/stop shortcut and keyboard play/pause key remain available.
The media row provides Back 10 seconds,
Pause/Resume, Forward 10 seconds, and Stop. The waveform animates only during
audible playback. It remains static during network/model generation,
inter-sentence pauses, pause, stop, and idle states.

## Privacy

- With ElevenLabs active, selected text and the selected voice ID are sent to
  ElevenLabs to synthesize audio.
- With local Kokoro active, synthesis runs on the Mac after the user downloads
  the model and Python dependencies.
- API keys are stored as generic passwords in macOS Keychain.
- Preferences and voice IDs are stored in `~/.config/just-aloud/config`.
- Runtime data and optional local-TTS files use `~/.local/share/just-aloud/`.
- Generated audio chunks are retained privately in the macOS temporary folder
  for the current app session. A newer complete recording replaces the previous
  one; partial requests do not. Quitting removes the temporary recordings.
- Files are saved permanently to Downloads only after pressing Download.
  Quitting the app never removes those explicitly downloaded files.
- Just Aloud does not include analytics or telemetry.

Review ElevenLabs' terms and privacy documentation before using its cloud
service with sensitive text.

## Independent installation and migration

| Item | Just Aloud namespace |
|---|---|
| App | `/Applications/Just Aloud.app` (DMG/Homebrew), `~/Applications/Just Aloud.app` (source installer) |
| Bundle ID | `space.exlumina.justaloud` |
| Executable | `JustAloud` |
| Command | `~/.local/bin/just-aloud` |
| Config | `~/.config/just-aloud/config` |
| Runtime data | `~/.local/share/just-aloud/` |
| Quick Action | `~/Library/Services/Speak Selection with Just Aloud.workflow` |
| Keychain service | `just-aloud-api-key` |

Just Aloud never silently uninstalls or overwrites Speak11. Choose
**Just Aloud → Welcome & Setup… → Migrate…** to copy compatible settings and a
Keychain credential. The original config, app, and Keychain item remain
unchanged, and the API key is copied through the Security framework without
being displayed.

## Uninstall

For a DMG installation, quit Just Aloud and move the app from Applications to
Trash. For Homebrew, run `brew uninstall --cask just-aloud`. These methods retain
your settings and Keychain credential. Do not use `--zap` if you want to keep data.

For a source installation, `uninstall.command` performs a full cleanup. It removes only Just Aloud's app, scripts,
Quick Action, config, runtime data, Keychain item, login item, and Accessibility
entry. Speak11 installations and data are not targeted.

## Local AI agent connector

Generate narration, search voices, save presets and export audio through a local
stdio MCP server backed by the same speech helpers as the app. See
[installation, tools and agent examples](agent/README.md). No release is required.

## Development

```bash
./scripts/verify.sh
./scripts/build.sh
```

The full suite validates Swift, Bash, and Python code; playback control and
state behavior; namespace isolation; migration fixtures; licensing; secret and
personal-data scans; and repository cleanliness. Release tooling signs nested
Mach-O files before the app and uses hardened runtime without `codesign --deep`
as a signing shortcut.

## Icon sources

[`Design/Icon/JustAloud.icon`](Design/Icon/JustAloud.icon) is the editable Apple
Icon Composer document. Layered SVGs, Default/Dark/Mono sources, Clear and
Tinted previews, the asset catalog, and the `.icns` fallback are included. The
system supplies app-icon masks, shadows, highlights, and materials.
Release builds compile the Icon Composer document with Xcode 26 so Finder,
Launchpad, and About can select the Aqua, Dark Aqua, or tintable rendition.

## Attribution and licenses

- [`LICENSE`](LICENSE): upstream Unlicense text, unchanged
- [`ATTRIBUTION.md`](ATTRIBUTION.md): Speak11 and creator attribution
- [`LICENSING.md`](LICENSING.md): code and brand licensing split
- [`BRAND.md`](BRAND.md): Just Aloud brand asset terms
- [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md): dependency audit
- [`CHANGES.md`](CHANGES.md): downstream changes from Speak11 `v1.1.0`

The Just Aloud name, icon, menu-bar artwork, and original brand artwork are
© 2026 Kian Konrad Tajbakhsh, all rights reserved. Source code remains under The
Unlicense; dependencies remain under their respective licenses.

OpenAI Codex assisted with parts of the downstream implementation, testing,
documentation, and release workflow. It is not presented as a legal author,
copyright owner, or conventional human contributor.
