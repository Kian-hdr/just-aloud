# Just Aloud 1.1.4

This update refines the macOS playback menu and credit display.

- Aligns playback controls and ElevenLabs usage on the same typography, spacing, track geometry, and right-hand guide.
- Shows the percentage remaining while the blue usage meter fills as credits are consumed.
- Shows exact remaining credits in the menu, with balance freshness available in the details.
- Uses plain Settings and Quit actions with text and icon hover feedback.
- Adapts the Voice submenu chevron to its opening direction.
- Makes selected voice names and checkmark-circle indicators blue, and keeps the copy button visible after copying a voice ID.
- Refines the download confirmation with a centered, full-width Finder action and balanced message spacing.
- Stabilizes shell verification probes and includes focused menu-layout and credit-state checks.

The universal macOS 13+ disk image is Developer ID signed, notarized, and stapled. Install by dragging Just Aloud to Applications, or use Homebrew:

```sh
brew install --cask kian-hdr/apps/just-aloud
```

Existing settings and speech provider configuration are preserved on upgrade.
