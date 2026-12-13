# Just Aloud Provider Kit

Just Aloud can send speech to an executable adapter you install locally. The
adapter receives text for synthesis and returns a WAV file. Keep the existing
player, keyboard shortcuts, and recording workflow while connecting your
preferred local engine or cloud speech service.

In Just Aloud, find **Add a Speech Engine** under **Settings → Speech**.
The setup card shows how to copy the [agent setup prompt](AGENT_PROMPT.txt),
install an adapter, and configure its credential.

## Try the macOS example

The [example adapter](example/synthesize) uses the system `say` command. It
runs locally, requires no API key, and writes 24 kHz mono PCM WAV. It uses the
system voice for automatic language, Samantha for English, and Anna for German.
The requested voice must be installed in macOS.

From the repository root, install the example under its own provider ID.

```bash
provider_dir="$HOME/.config/just-aloud/providers/macos-system-voice"
mkdir -p "$provider_dir"
/usr/bin/install -m 700 Provider_Kit/example/synthesize "$provider_dir/synthesize"
/usr/bin/install -m 600 Provider_Kit/example/name.txt "$provider_dir/name.txt"
```

Open Just Aloud Settings, choose **Custom Provider** as the speech engine, and
select **macOS System Voice**. Just Aloud uses a custom adapter only when you
select it. Automatic fallback stays within the built-in engines.

## Adapter contract

Place an executable named `synthesize` in
`~/.config/just-aloud/providers/<id>/`. The provider ID uses one to 48 lowercase
ASCII letters, digits, or hyphens and starts with a letter or digit. The executable
must be a regular file you own. An optional `name.txt` gives the display name on
its first line. Development instances that set `JUST_ALOUD_CONFIG_DIR` look for
the `providers` directory under that configuration root.

Each invocation follows this interface.

```text
synthesize --output /absolute/private/temp/speech.wav --language auto|en|de
```

- Read one UTF-8 sentence from standard input through EOF. EOF may arrive
  without a newline. `auto` lets the provider choose a language. `en` and
  `de` communicate an explicit language choice.
- Create the WAV at the supplied path, which starts out absent. Exit with status
  zero only after writing and closing a valid WAV that contains audio. Standard
  16-bit PCM is a portable output format. Return a nonzero status on failures.
  Write temporary results beside the output and rename them into place after
  validation if your provider exposes partially written files.
- The working directory is the adapter directory. Just Aloud supplies `HOME`,
  `PATH` (`/usr/bin:/bin`), `TMPDIR`, and `LANG`. Use the executable's
  shebang or absolute paths for additional runtimes and tools.
- Treat input as data and quote paths. Keep selected text out of arguments,
  console output, temporary filenames, and diagnostics. Just Aloud discards
  adapter stdout and stderr and reports a generic failure in the app. Adapters
  may write a short sanitized stderr message for direct testing.
- Run in the foreground for the lifetime of the request. Clean up temporary
  files on failure and cancellation. Keep credentials in the adapter's own
  private store. Just Aloud does not pass its ElevenLabs credential to the
  adapter.

## Test an adapter

Use neutral test text and inspect the resulting WAV without playing it.

```bash
(
    set -e
    probe_dir="$(mktemp -d)"
    cleanup() {
        [ ! -f "$probe_dir/check.wav" ] || /bin/unlink "$probe_dir/check.wav"
        /bin/rmdir "$probe_dir"
    }
    trap cleanup EXIT
    printf '%s' 'This is a short synthesis check.' |
        Provider_Kit/example/synthesize --output "$probe_dir/check.wav" --language auto
    /usr/bin/afinfo "$probe_dir/check.wav"
)
```

When building an adapter with a coding agent, provide this contract and the
provider's official API documentation. Ask for a short WAV fixture, explicit
timeouts, and tests for both success and failure. Review the executable before
installing it. Each adapter runs under your macOS user and can send selected text
to a provider it contacts.
