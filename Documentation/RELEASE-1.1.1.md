## Just Aloud 1.1.1

- Playback recovers from missed audio callbacks and handles interrupted streams more predictably.
- Automatic mode can fall back to built-in macOS speech or an installed Kokoro engine.
- A three-step Welcome tutorial guides engine setup, Accessibility, and first playback. It also links to the custom speech engine guide.
- A redesigned Settings panel brings language, voice, shortcut, and usage controls together. Settings opens in front of other windows on the current Space.
- Record system-wide shortcuts with single press, double press, or hold-to-read activation.
- See remaining ElevenLabs credits in the menu bar and detailed usage under General. Settings and Quit share a compact footer.
- Download a WAV to keep it. Temporary recordings expire after one hour or when you quit.
- Add your own speech engine with the [Provider Kit](https://github.com/Kian-hdr/just-aloud/tree/just-aloud-v1.1.1/Provider_Kit) and its copyable agent prompt. This release retires the legacy Just Aloud MCP connector.

### Install

Download the DMG below, open it, and drag **Just Aloud.app** into Applications.
The universal build supports Apple Silicon and Intel on macOS 13 or later.
Kokoro requires Apple Silicon.

Just Aloud is maintained by Kian Konrad and is based on Speak11 by Stefano Martiniani.
