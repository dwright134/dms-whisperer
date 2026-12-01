# Whisperer

Voice dictation for Linux: records your voice, transcribes it **locally** with whisper.cpp,
and types the result wherever your cursor is focused (plus copies it to the clipboard). Optional
cloud AI transcription cleans up and formats in one pass.

Built as a [DMS](https://duxlabs.dev) bar widget for niri/Wayland.

<p align="center">
  <img src="docs/popout.png" alt="Whisperer popout — status, Record/AI buttons, and recent transcripts" width="360">
  <br>
  <em>The popout: dictation controls plus your recent transcripts (click to copy, keyboard icon to re-type at the cursor).</em>
</p>

## How it works

```
right-click pill / popout Record button / IPC / your keybind
  → pw-record (PipeWire, 16kHz mono WAV → private $XDG_RUNTIME_DIR directory)
  → ffmpeg silence gate (skip empty clips)
  → local backend (whisper-cli / whisper-ctranslate2 / whisper-server)   ── or ──   audio-capable AI model (OpenRouter / Gemini)
  → wtype (types transcript at focused cursor)
  + dms cl copy (clipboard)
```

## Requirements

- **DMS** ≥ 2.0.0 (the host shell). For DMS 1.x, see [the pinned installation instructions](#pinning-whisperer-on-dms-1x).
- **PipeWire** — `pw-record` (capture), `pw-cli` (echo-cancel), `pw-play` (sound cues)
- **ffmpeg** — silence detection before transcription
- **wtype** — types the transcript into the focused window
- **curl** — model downloads, server health checks, and cloud/server transcription
- **flock** (util-linux) — coordinates media restoration and temporary-file cleanup
- **XDG_RUNTIME_DIR** — a writable, user-owned runtime directory, normally provided by the login session
- For local transcription, choose **whisper.cpp**, **faster-whisper**, or a running **whisper-server**.
  See [local backends](#local-backends). AI-only dictation needs no local backend.
  CLI backends also need a downloaded model, available in the settings model manager.

Optional:

- **secret-tool** (gnome-keyring) — stores AI API keys in the login keyring instead of the
  settings JSON. Only needed for AI transcription.
- **playerctl** — pauses media players while recording when PipeWire echo-cancellation isn't
  available (fallback for "remove background music").
- PipeWire **`libpipewire-module-echo-cancel`** — preferred path for removing speaker audio from
  the recording.

## Installation

### From the DMS plugin registry (recommended)

Install straight from within DMS — no manual file management, and updates are one click/command:

- **In-app**: DMS Settings → **Plugins** → **Browse**, find *Whisperer*, and install.
- **CLI**: `dms plugins install whisperer`

This clones the plugin into `~/.config/dms/plugins/` and wires it up automatically.
Update later with `dms plugins update whisperer`; remove with `dms plugins uninstall whisperer`.

### Manual (git clone)

Clone directly into the plugins directory — the repo root **is** the plugin (manifest at the top),
so no symlink or subfolder juggling:

```fish
git clone https://github.com/dwright134/dms-whisperer.git \
  ~/.config/dms/plugins/whisperer

systemctl --user reload dms.service   # or: dms restart
```

DMS watches the plugins folder, so it's usually picked up immediately; the reload guarantees it.
Update later with `git -C ~/.config/dms/plugins/whisperer pull`.

### Pinning Whisperer on DMS 1.x

[Whisperer v0.5.4](https://github.com/dwright134/dms-whisperer/releases/tag/v0.5.4) is the last release that supports DMS 1.x. Install its source archive as a fixed snapshot so the DMS 1.x updater cannot pull the DMS 2.x release into your installation.

If you installed Whisperer from the plugin browser, uninstall it there first. If you installed it manually, move the existing plugin folder outside the plugins directory. Download **Source code (tar.gz)** from the v0.5.4 release and run this from the download directory:

```sh
plugin_dir="${XDG_CONFIG_HOME:-$HOME/.config}/DankMaterialShell/plugins/whisperer"
mkdir -p "$(dirname "$plugin_dir")"
mkdir "$plugin_dir" &&
  tar -xzf dms-whisperer-0.5.4.tar.gz --strip-components=1 -C "$plugin_dir"
```

Enable Whisperer in Settings → Plugins and keep the snapshot installed until you upgrade to DMS 2.x.

### After installing

1. **A local backend** — see [Local backends](#local-backends). whisper.cpp is the default and the
   plugin finds it on `PATH` automatically (the settings page shows a ✓ with the detected path, or a
   warning + re-detect button). To use faster-whisper instead, install it and pick it under
   **Settings → Transcription → Local backend** — only installed backends are offered.
2. **Choose a model** — both whisper.cpp and faster-whisper have a model manager in the settings
   (DMS Settings → Plugins → Whisperer) with download / cached / delete. `base.en` is a good default;
   Download one, then click it to make it active. `tiny.en` is fastest; `small`/`small.en` are more
   accurate; pick a multilingual model (`small`) if you dictate in a language other than English or
   want auto-detect.
3. **A keybind** (optional) — Whisperer doesn't claim any global shortcut. Dictation is started by
   **right-clicking the bar mic pill** (quick local toggle), from the **Record** / **AI** buttons
   in the popout (left-click the pill to open it), or via IPC (`dms ipc call whisperer toggle` /
   `toggleAi`). If you want a hotkey, bind those IPC calls to whatever keys are free — see
   [Keybindings](#keybindings).

Until the selected local backend is ready — each needs its command **and** a downloaded model — the
Record button is disabled and tells you what's missing, so nothing records a clip it can't transcribe. (AI mode only needs an API key; local
transcription is just its fallback.)

## Local backends

Local transcription runs through a **backend** you install yourself — the plugin bundles none of
them (no binaries, no vendored source). Whisperer auto-detects which are on your `PATH` and lets you
choose one in **Settings → Transcription → Local backend**; only installed backends appear in the
picker. None of this is needed for **AI dictation**, which runs on a cloud provider and only needs
an API key (local transcription is just its fallback) — if you only use AI mode, skip this section.

| Backend | Command | Model source | Best for |
|---------|---------|--------------|----------|
| **whisper.cpp** | `whisper-cli` | Whisperer's model manager (`.bin` files) | GPU builds (Vulkan/CUDA); the built-in downloader |
| **faster-whisper** | `whisper-ctranslate2` | Whisperer's model manager | Fastest on CPU (CTranslate2 int8) |
| **whisper-server** | `whisper-server` (running) | Whisperer's model manager (shared with whisper.cpp) | Lowest latency — the model stays loaded between dictations |

whisper.cpp is the default. Every backend has an in-settings model manager (download, cached
indicator, delete); whisper.cpp and whisper-server share the same `ggml-*.bin` files, faster-whisper
stores model directories under `~/.local/share/whisperer/faster-whisper`. A model must be downloaded
before you can select it — no backend fetches models implicitly. For whisper-server, clicking a
model hot-swaps it into the running server (`POST /load`). The server's startup default stays
under your control.

### whisper.cpp

Whisperer finds the CLI on your `PATH` under the names `whisper-cli`, `whisper-cpp`, or
`whisper.cpp` (and falls back to a configured path if it's off `PATH`).

**From your package manager** (simplest — pick what your distro ships):

```fish
# Arch (AUR)
paru -S whisper.cpp          # or: yay -S whisper.cpp
# Nix
nix profile install nixpkgs#openai-whisper-cpp
# macOS / Linuxbrew
brew install whisper-cpp
```

Package binary names vary (`whisper-cli`, `whisper-cpp`); Whisperer checks all of them.

**Or build from upstream** (a local CPU build, tuned to your machine):

```fish
git clone https://github.com/ggml-org/whisper.cpp
cmake -S whisper.cpp -B whisper.cpp/build -G Ninja \
  -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF
ninja -C whisper.cpp/build whisper-cli
cp whisper.cpp/build/bin/whisper-cli ~/.local/bin/   # ~/.local/bin is on PATH
```

(`GGML_NATIVE` is left on — since it's your own machine, `-march=native` is exactly what you want.)

**For a GPU build**, drop `-DBUILD_SHARED_LIBS=OFF` and add the backend flag — `-DGGML_VULKAN=ON`
(Vulkan) or `-DGGML_CUDA=ON` (CUDA) — plus that backend's dev packages (e.g. Vulkan headers +
`shaderc`/`spirv-headers`, or the CUDA toolkit). The resulting binary links backend `.so` files, so
keep them alongside it (or set an rpath). When Whisperer detects a GPU-capable `whisper-cli`, the
**Use GPU** toggle appears under the backend picker. Note that a weak/integrated GPU is often slower
than the CPU path, so it's off by default — benchmark before leaving it on.

### faster-whisper

The fastest option on CPU. Install the `whisper-ctranslate2` CLI (a drop-in, CTranslate2-backed
whisper command):

```fish
# Any distro (recommended) — isolated with pipx
pipx install whisper-ctranslate2

# Arch
sudo pacman -S python-pipx && pipx install whisper-ctranslate2
# Debian/Ubuntu
sudo apt install pipx && pipx install whisper-ctranslate2
# Fedora
sudo dnf install pipx && pipx install whisper-ctranslate2
```

Make sure `~/.local/bin` is on your `PATH` so the pipx command is found (`command -v
whisper-ctranslate2` should print a path). Download a model in **Settings → Transcription → Model**,
then select it. The plugin runs it with `--compute_type auto`, so CPU gets int8 and a CUDA-enabled
CTranslate2 uses the GPU automatically.

### whisper-server

Every CLI dictation pays a fixed startup cost — spawning the process and loading the model — before
transcription even starts (roughly 1.5 s for `small` on a desktop CPU, more for faster-whisper,
which also boots a Python interpreter). whisper.cpp ships an HTTP server that loads the model
**once** and answers transcription requests from RAM; Whisperer talks to it with `curl`, so each
dictation costs only the actual inference.

It builds from the same tree as `whisper-cli` (see the whisper.cpp build above — same flags apply,
including GPU backends):

```fish
ninja -C whisper.cpp/build whisper-server
cp whisper.cpp/build/bin/whisper-server ~/.local/bin/
```

Run it with the threads/GPU tuning you want — those are fixed for the server's lifetime, while
language, translate, and custom vocabulary apply per dictation, and the model can be swapped live
from Whisperer's model manager:

```fish
whisper-server -m ~/.local/share/whisperer/models/ggml-small.bin -ng -t 6 \
  --host 127.0.0.1 --port 8910
```

(`-ng` forces CPU; drop it for a GPU build with a capable card. The server and the whisper.cpp
backend share the models in `~/.local/share/whisperer/models/`.) To have it always running, wrap
that command in a systemd user service:

```ini
# ~/.config/systemd/user/whisper-server.service
[Unit]
Description=whisper.cpp inference server

[Service]
ExecStart=%h/.local/bin/whisper-server -m %h/.local/share/whisperer/models/ggml-small.bin \
    -ng -t 6 --host 127.0.0.1 --port 8910
Restart=on-failure

[Install]
WantedBy=default.target
```

```fish
systemctl --user daemon-reload && systemctl --user enable --now whisper-server
```

Then pick **whisper-server** under **Settings → Transcription → Local backend** (it appears once the
server answers its health probe — hit the rescan button after starting it) and set the **Server
URL** if you changed the port. The model stays resident while the server runs (~600 MB for `small`).

**Switching models**: click a downloaded model in the settings model manager — it's hot-swapped into
the running server (`POST /load`, a second or two). Whisperer does not edit your systemd service.
To persist a different startup model, update the `-m` argument in your own service or launch command.
For a systemd service, run `systemctl --user daemon-reload` after editing the unit.

## Usage

- **Bar pill**: speaker bars (idle) → red pulsing stop icon + elapsed (recording) → waveform +
  "…" (transcribing). **Right-click** is a quick toggle for local dictation; **left-click** opens
  the popout (where the Record / AI buttons live). Left-click is deliberately *not* wired to
  recording — reflexively left-clicking a status pill to open its popout would start recordings by
  accident.
- **IPC** (the primary interface, bind it to any key you like): `dms ipc call whisperer
  toggle|toggleAi|start|startAi|stop|cancel|status`. `toggle` is local dictation, `toggleAi` is
  AI-cleanup dictation; running `toggleAi` mid-recording upgrades the current recording to AI mode.
- **Overlay** (bottom- or top-center): live waveform of real mic levels while
  recording (click it to stop, `Esc` to cancel), bouncing dots while transcribing, transcript
  preview flash when done.
- **Popout** (click the pill): **Record** / **AI** buttons to start dictation, last 20 transcripts
  (click to copy, keyboard icon to re-type at cursor), clear history, open settings.

## Keybindings

Whisperer claims no global shortcut of its own — you bind the IPC calls to whatever keys are free.
The `whisperer` IPC target exposes these functions:

| Function    | What it does                                                                 |
|-------------|------------------------------------------------------------------------------|
| `toggle`    | Start/stop **local** dictation (selected backend)                            |
| `toggleAi`  | Start/stop **AI** dictation; run mid-recording to upgrade the take to AI mode |
| `start`     | Start local dictation (no-op if already recording)                           |
| `startAi`   | Start AI dictation (no-op if already recording)                              |
| `stop`      | Stop recording and transcribe                                                |
| `cancel`    | Discard the current recording without transcribing                           |
| `status`    | Print the current state (`idle` / `recording` / `transcribing` / `error`)    |

Each is invoked as `dms ipc call whisperer <function>`, e.g. `dms ipc call whisperer toggle`.

### Binding from DMS Settings

In **DMS Settings → Keybinds**, add a bind and set its action type to **Run Command** (not *DMS
Action*), then enter:

```
dms ipc call whisperer toggle
```

> **Why not the "DMS Action" dropdown?** That dropdown is a fixed list of DMS's own built-in IPC
> actions, baked into the shell — it doesn't discover plugin IPC handlers, so Whisperer (and any
> other plugin) will never appear there. This is by design; **Run Command** is the supported path
> for plugin IPC, and it runs the exact same call under the hood.

### Binding directly in niri

Or add the binds to `~/.config/niri/dms/binds.kdl` — picking keys that aren't already taken:

```kdl
// example — choose any free combo
Mod+Shift+D { spawn "dms" "ipc" "call" "whisperer" "toggle"; }
Mod+Shift+A { spawn "dms" "ipc" "call" "whisperer" "toggleAi"; }
```

(This is a DMS-managed file — re-add the binds if DMS ever regenerates it.)

## Features

- **Pre-flight gate**: recording is blocked until a working local pipeline is present — the
  whisper.cpp binary and the selected model file. The Record button disables and shows the reason
  instead of recording a clip that can't be transcribed; it re-checks each time the popout opens,
  so installing the pieces ungates it without a restart.
- **AI transcription** (`toggleAi`): the audio itself is sent (base64, in-memory pipe) to an
  audio-capable model, which transcribes *and* formats in one pass — fillers/false starts removed,
  self-corrections applied, "new paragraph"-style commands honored — but the model is told never to
  add breaks on its own, so output stays on one line unless you ask. Custom vocabulary and snippet
  triggers are injected into the prompt so jargon is spelled right without whisper in the loop.
  Two providers, selectable in settings:
  - **OpenRouter** — model dropdown fetched live and filtered to audio-input models (default
    `google/gemini-3.5-flash`). Requests carry `X-Title: Whisperer` so a shared key shows per-app
    usage.
  - **Google (Gemini API)** — free-tier friendly; key from aistudio.google.com/apikey, model
    dropdown fetched from the account's catalog once a key is set (default `gemini-2.5-flash`).

  On any API failure it falls back to local whisper so the dictation isn't lost. Keys live in the
  login keyring (via `secret-tool`), never in the settings JSON, and are passed to curl via the
  environment, never argv.
- **Custom vocabulary**: add names, jargon, and tricky spellings in settings; they're passed to
  whisper as an initial prompt (`--prompt` + `--carry-initial-prompt`) to bias decoding. Keep the
  list to a few dozen entries — the prompt is capped at ~224 tokens and biasing weakens as it grows.
- **Languages & translation**: pick the dictation language in settings (English, auto-detect,
  Spanish, French, German — non-English needs a multilingual model), and optionally translate the
  output to English: locally via whisper's translate task (`-tr`), and in AI mode the model is
  instructed to translate instead of preserving the spoken language.
- **Backend tuning**: under the local-backend picker, a **CPU threads** slider (drives
  whisper.cpp `-t` and faster-whisper `--threads`, with its maximum capped to the machine's
  thread count) and, for whisper.cpp, a **Use GPU (Vulkan/CUDA)** toggle. The toggle only
  appears when the detected `whisper-cli` was actually built with a GPU backend, and is off by
  default (it adds `--no-gpu`) — integrated GPUs are frequently slower than the CPU, so benchmark
  before enabling. Neither applies to whisper-server, whose threads/GPU are fixed by its own
  startup flags; it gets a **Server URL** field instead, and model clicks hot-swap the running
  server.
- **Voice snippets**: define trigger phrase → full text pairs. The expansion is typed when the
  *entire* dictation matches a trigger (ignoring case/punctuation, in both local and AI mode) —
  triggers inside longer sentences are left alone. `\n` in the expansion becomes a real line break.
- **Newline-safe typing**: line breaks (AI formatting, snippet expansions) are sent as Shift+Enter
  key events, not literal Returns, so they insert a break in chat-style inputs instead of
  submitting mid-dictation.
- **Silence gate**: if the recording's peak level is below -40 dB, transcription is skipped
  entirely (no whisper hallucinations typed into the focused window). Non-speech tokens are also
  suppressed (`--suppress-nst`) and bracketed annotations scrubbed; output with no real words is
  dropped.
- **Remove background music**: strip speaker audio from the recording using PipeWire echo
  cancellation when available, falling back to pausing media players (playerctl) while recording.
  The echo-cancel source is held by a detached process so reloads and shell restarts do not repeatedly
  create a new microphone device. Turning this setting off stops the holder. Disabling or removing
  the plugin while it is on leaves the holder and source until logout. Turn the setting off before
  removal, or run `pkill -f 'whisperer-aec-holde[r]'` to stop it manually.
- **Auto-stop on silence** (off by default): stop on its own after a configurable 1–15 s of
  silence. It only arms once you've said something, and voice detection is relative to an adaptive
  noise floor, so mic volume and room noise don't need tuning. Either way there's a 5-minute cap.
- **Sound cues**: freedesktop chimes on start / done / error (toggleable).

Recordings, media-pause markers, and CLI output use a unique mode-0700 directory under
`$XDG_RUNTIME_DIR` for each take. Recordings are created with a private umask. Whisperer removes
the directory after success, silence, cancellation, terminal failure, or widget teardown. An AI
failure keeps the audio only while the fallback prompt is open. Abrupt process termination may
leave private files until the login session's runtime directory is cleared.

Backend checks run on load, settings changes, popout opening, and recording startup. There is no
periodic idle polling. Only the selected whisper-server backend is probed by the widget; the
settings backend picker also checks the server when scanning available backends.

## Repo layout

The repo is *only* the plugin — no bundled binary or vendored source:

```
dms-whisperer/            ← the plugin (this repo root)
  plugin.json             ← manifest
  Whisperer.qml           ← bar widget, state machine, overlay window, popout
  WhispererSettings.qml   ← settings UI + model manager
  Sounds/                 ← start/done/error cues
```

External runtime pieces, installed on the host (not part of this repo):

- `whisper-cli` on `PATH` (e.g. `~/.local/bin/whisper-cli`) — see [whisper.cpp binary](#whispercpp-binary)
- `~/.local/share/whisperer/models/` — ggml models (`base.en` default), downloaded in-app
- `~/.config/niri/dms/binds.kdl` — any optional keybinds you add for `toggle` / `toggleAi`

(If you build whisper.cpp locally, keep that checkout *outside* the plugin directory so it never
ends up in the plugin you distribute.)

## Debugging

```fish
qs list --all                      # find the shell instance
qs log -i <instance-id> | grep -i whisperer
dms ipc call whisperer status
```

## License

[MIT](LICENSE) © Daniel Wright
