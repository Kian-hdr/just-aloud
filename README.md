<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/README_Wordmark_Dark.svg">
    <img src="docs/assets/README_Wordmark_Light.svg" width="194" height="42" alt="Just Aloud">
  </picture>
</p>

<p align="center">Listen to selected text from your Mac’s menu bar.</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Design/Icon/Previews/icon-composer-Dark.png">
    <source media="(prefers-color-scheme: light)" srcset="Design/Icon/Previews/icon-composer-Default.png">
    <img src="Design/Icon/Previews/icon-composer-Default.png" width="96" alt="Just Aloud macOS app icon">
  </picture>
</p>

<p align="center">
<a href="https://github.com/Kian-hdr/just-aloud/releases/download/just-aloud-v1.1.5/Just-Aloud-1.1.5.dmg"><img src="docs/assets/downloads/download_1.svg" width="240" height="48" alt="Download for macOS"></a>
</p>

<p align="center"><a href="https://github.com/Kian-hdr/just-aloud/releases/download/just-aloud-v1.1.5/Just-Aloud-1.1.5.dmg">DMG · v1.1.5 · Universal · macOS 13+</a></p>

<p align="center"><a href="#homebrew-installation">Install with Homebrew</a> · <a href="https://github.com/Kian-hdr/just-aloud/releases/tag/just-aloud-v1.1.5">Release notes</a></p>

Just Aloud reads selected text from your Mac’s menu bar. Use ElevenLabs, built-in
macOS speech, optional Kokoro, or an adapter for a speech provider you choose.

> **Independent and unofficial.** Just Aloud is based on
> [Speak11](https://github.com/smcantab/speak11), originally created by Stefano
> Martiniani. It is maintained by Kian Konrad and is not affiliated
> with or endorsed by Speak11 or ElevenLabs.

## Welcome and setup

| Dark appearance | Light appearance |
|---|---|
| ![Choose a speech engine in dark appearance](Documentation/Screenshots/welcome-dark.png) | ![Choose a speech engine in light appearance](Documentation/Screenshots/welcome-light.png) |

Welcome starts with ElevenLabs. Connect your API key, or select **macOS** for
offline voices or **Custom** for an installed adapter. Then allow Accessibility
in [the second step](Documentation/Screenshots/welcome-accessibility.png) to
enable reading selected text.

## Settings

| Speech and provider setup | Voices |
|---|---|
| ![Engine, language, and provider setup controls](Documentation/Screenshots/speech-settings.png) | ![Built-in voices and the custom voice field](Documentation/Screenshots/voices-settings.png) |

| Keyboard | General |
|---|---|
| ![Shortcut and Accessibility settings](Documentation/Screenshots/keyboard-settings.png) | ![Credit usage, recording retention, and application settings](Documentation/Screenshots/general-settings.png) |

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
- Sentence-pause slider from 0–1 second, with exact millisecond entry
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
24 kHz mono PCM; local synthesis uses the installed Kokoro runtime. An older audio helper falls back to buffered playback.

### Download a recording

Use the download arrow to the right of the playback controls. It saves a WAV
to Downloads, preserving the recorded playback speed and sentence pauses.
If generation is still running, the download waits for the full recording.
Manual pauses, seeking, and replaying are not added to the exported audio.
An interrupted or failed generation does not replace the previous complete
recording. The most recent completed recording is available for one hour after playback or until you quit the app. Downloads are permanent copies.
[View the download confirmation](Documentation/Screenshots/download-confirmation-dark.png).

### Menu layout

Playback controls stay at the top, followed by Voice, Speed, Sentence Pause,
and ElevenLabs usage. The Voice submenu chevron points toward the side where
the submenu opens. The selected voice is identified by a blue checkmark circle
and matching title. Custom voice IDs can be copied without changing the copy icon.
[View the Voice submenu](Documentation/Screenshots/voice-menu-dark.png).
Open Settings or quit with the plain buttons at the bottom.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Documentation/Screenshots/menu-dark.png">
    <img src="Documentation/Screenshots/menu-light.png" width="430" alt="Just Aloud playback controls and credit usage">
  </picture>
</p>

The usage meter fills as ElevenLabs credits are used, while the percentage
shows what is left. The exact number of credits left appears underneath.
General Settings shows credits used, credits remaining, the plan allowance,
and the reset date when ElevenLabs provides it. Hover for the exact balance
and refresh time. If a refresh fails, the menu keeps the last verified
balance and the details show its freshness. With no verified balance,
the row shows the current status.

Usage refreshes only read ElevenLabs'
[subscription endpoint](https://elevenlabs.io/docs/api-reference/user/subscription/get/).
They never generate speech or make additional TTS requests. The ElevenLabs
balance remains accessible even when the local speech engine is selected.

**Settings** groups engine, language, playback, models, and offline fallback
under **Speech**, voice choices under **Voices**, shortcuts under **Keyboard**, and
account, startup controls, and About under **General**. Automatic speech uses the selected offline engine when ElevenLabs
is unavailable before playback starts. Built-in macOS voices need no separate
model installation. Select Kokoro if it is installed, or choose None to
disable automatic fallback. Choose
**Change shortcut** to record a key or key combination, or **Restore default**
to bring back Right Shift and Option–Shift–/. Recorded shortcuts support
single press, double press, or hold to read until released. The app uses macOS Accessibility
and does not need Karabiner.

Existing Style and Speaker Boost preferences are preserved even though they
no longer have main-menu controls. Unsupported model options are not sent.

## Requirements

- macOS 13 Ventura or later
- Universal app for Apple Silicon and Intel; local runtime validation was
  performed on Apple Silicon
- Apple Silicon for optional local Kokoro TTS
- An ElevenLabs API key when using ElevenLabs. Built-in macOS speech works offline.
- Accessibility permission for Right Shift taps and the global `⌥⇧/` shortcut

## Install

### Direct download

Download [Just-Aloud-1.1.5.dmg](https://github.com/Kian-hdr/just-aloud/releases/download/just-aloud-v1.1.5/Just-Aloud-1.1.5.dmg),
open the disk image, and drag **Just Aloud.app** onto **Applications**.
Eject the disk image and open Just Aloud from Applications. No Homebrew or
installation script is required. Releases use Developer ID signing and are notarized by Apple.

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
brew install --cask kian-hdr/apps/just-aloud
```

Homebrew installs the same signed and notarized application published on the
GitHub release.

## ElevenLabs setup

1. Create an API key in your ElevenLabs account with Text-to-Speech and User
   Read access.
2. Open **Settings → General → API key → Manage…**. Just Aloud stores the key
   in macOS Keychain.
3. To add a custom voice, open **Settings → Voices** and paste its ElevenLabs voice ID.
4. Just Aloud fetches the voice name and stores the name and ID locally.

## Accessibility setup

On first launch, choose **Open Accessibility Settings…** in Welcome & Setup and allow Just Aloud in
**System Settings → Privacy & Security → Accessibility**. If Just Aloud is missing, use **+** to add it from Applications. This permission is
used for Right Shift playback taps and reading selected text with `⌥⇧/`. You
can reopen the guidance from **Settings → General → Welcome & Setup…**.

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
- Built-in macOS speech runs locally. Kokoro also runs locally after its model
  and Python dependencies are installed.
- Custom adapters receive selected text and use their own credentials. Review
  the adapter and the provider it contacts before using it with sensitive text.
- API keys are stored as generic passwords in macOS Keychain.
- Preferences and voice IDs are stored in `~/.config/just-aloud/config`.
- Runtime data and optional local-TTS files use `~/.local/share/just-aloud/`.
- The most recent complete recording stays in the macOS temporary folder for up
  to one hour after playback or until you quit. Partial requests do not replace it.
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
**Settings → General → Import Speak11 Settings…** to copy compatible settings and a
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

## Add a speech provider with a coding agent

1. Choose **Custom → Add an Engine…** on the first Welcome page, or open **Settings → Speech**. In **Add a Speech Engine**, select **Copy Setup Prompt**.
2. Paste the prompt into a coding agent that can use files and run commands on your Mac.
   Tell it which speech provider and voice you want.
3. Let the agent build and test an adapter with the [Provider Kit](Provider_Kit/README.md).
   Configure the provider’s credentials through its own secure setup.
4. Reopen Settings, choose **Custom** under Engine, and select the installed provider.

The bundled kit includes an offline macOS example and a
[plain-text agent prompt](Provider_Kit/AGENT_PROMPT.txt). The adapter interface
also works for developers who prefer to write one themselves.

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
Release builds compile the Icon Composer document so Finder,
Launchpad, and About can select the Aqua, Dark Aqua, or tintable rendition.

## Attribution and licenses

- [`LICENSE`](LICENSE): upstream Unlicense text, unchanged
- [`ATTRIBUTION.md`](ATTRIBUTION.md): Speak11 and creator attribution
- [`LICENSING.md`](LICENSING.md): code and brand licensing split
- [`BRAND.md`](BRAND.md): Just Aloud brand asset terms
- [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md): dependency audit
- [`CHANGES.md`](CHANGES.md): downstream changes from Speak11 `v1.1.0`

Created by Kian Konrad, based on Stefano Martiniani’s Speak11.

The Just Aloud name, icon, menu-bar artwork, and original brand artwork are
© 2026 Kian Konrad, all rights reserved. Source code remains under The
Unlicense; dependencies remain under their respective licenses.

OpenAI Codex assisted with parts of the downstream implementation, testing,
documentation, and release workflow. It is not presented as a legal author,
copyright owner, or conventional human contributor.
