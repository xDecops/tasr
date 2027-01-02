# TASR

![TASR — offline voice dictation for Omarchy, powered by TinyASR](preview.jpg)

**Offline voice dictation for [Omarchy](https://omarchy.org)** — this
repository is the complete project *and* the `tasr.panel` bar plugin,
powered by [TinyASR](https://github.com/dkaraush/tinyasr) (Telegram,
Apache-2.0).

Press a key, speak, press again — the transcript is typed into your focused
window. Everything runs on your machine:

- **~40 MB per language pack** (vs. ~485 MB–2.2 GB for other backends)
- **75 languages**, auto-detected per dictation (`tinylid`)
- **punctuation, capitalization, paragraph breaks** built in
- no account, no license, no network after install

## Install

**As an Omarchy plugin** (places the `tasr.panel` widget in your bar):

```bash
omarchy plugin add https://github.com/xDecops/tasr
bash ~/.config/omarchy/plugins/tasr.panel/install.sh
```

**As a plain repo:**

```bash
git clone https://github.com/xDecops/tasr && cd tasr
./install.sh                     # languages from config (default: en)
./install.sh --langs de,en       # ADD languages (union — never drops installed ones)
./install.sh --no-keybind        # don't add the keybinding
```

The installer is idempotent: it skips whatever already exists (Rust toolchain,
engine build, models, config, keybinding), so re-running it is how you update.
The engine is **pinned** to a reviewed upstream commit (`TINYASR_SHA` in
`install.sh`) — bump it there to track TinyASR releases.

Requirements: `gcc`, `curl`, `git`, `ffmpeg`, `jq`, `pw-record` (PipeWire),
`wtype`, `python3`, `wl-copy`, `pw-play`, and a Rust toolchain — install it
with your package manager first (e.g. `omarchy pkg add rust`; an existing
rustup toolchain works too).

Sizes on a fresh machine: engine source is fetched as **one pinned commit,
sparse — a few MB** (upstream keeps its 1.3 GB of model files out of it; the
full commit SHA in `install.sh` is validated *before* fetching and the tree is
checked out detached before anything builds), models ≈ 100 MB downloaded from
HuggingFace.

## Use

Press **Alt + X** (configurable) and speak, press again to finish. The result
is typed where your cursor is.

```bash
tasr file.wav                # the short command: transcribe any WAV (JSON)
tinyasr-dictate            # toggle: start / stop + transcribe + type
tinyasr-dictate status     # {"phase":"idle|recording","daemon":"up|down"}
tinyasr-dictate cancel     # discard the current recording
tinyasr-dictate daemon-stop  # stop the warm model daemon (it restarts on demand)
tinyasr-transcribe file.wav        # same as `tasr`, full name
tinyasr-transcribe --lang sk file.wav
```

### Test it without the microphone

```bash
curl -fsSL -o /tmp/jfk.flac https://raw.githubusercontent.com/openai/whisper/main/tests/jfk.flac
ffmpeg -i /tmp/jfk.flac -ar 16000 -ac 1 /tmp/jfk.wav
tinyasr-transcribe /tmp/jfk.wav
```

Expected (auto-detected `lang:"en"`): `{"text":"And so my fellow Americans. Ask
not what your country can do for you. Ask what you can do for your country.", ...}`

## How it works

```
Alt+X ─► tinyasr-dictate ─► pw-record (16 kHz wav, until 2nd press)
          │   (spawns the daemon at start → models warm WHILE you speak)
          ▼
   ┌─ tinyasr-transcribe --serve (resident daemon, ~55 MB RAM) ─┐
   │   tinylid + packs stay loaded in RAM (unix socket)         │
   └───────────────► tinyasr-transcribe (cold CLI fallback) ◄───┘
          │
          ├─ tinylid  → detects your language (en/sk/…)
          ├─ silero VAD → speech/silence
          └─ pack (.tzf) → text + punctuation + paragraphs
          │
          ▼
   vocab.txt fixes → wtype into the focused window
                     notification + history log
```

The daemon keeps the models warm so each dictation only pays for inference.
Without it (or if it dies mid-session) the cold one-shot CLI is used instead —
slower, never broken. It answers **one request at a time**: a second,
concurrent dictation waits up to 60 s and then falls back to the cold CLI
(correct, just slower — dictation itself is serialized by a lock anyway).
Measured on an i5-8350U, per 11-second clip:

| path | time |
|---|---|
| cold, before tuning | 3.4 s |
| cold, threads=4 | 2.7 s |
| **warm daemon (auto language)** | **~1.5 s** |
| warm daemon (fixed language) | ~1.0 s |

Typical short sentences land around a second end-to-end.

Files it manages:

| Path | What |
|------|------|
| `~/.local/bin/tinyasr-transcribe` | engine CLI (C) |
| `~/.local/bin/tinyasr-dictate` | dictation flow (bash) |
| `~/.local/bin/omarchy-dictation-tasr` | Omarchy dictation adapter |
| `~/.local/share/tinyasr/models/` | language packs + VAD + lid |
| `~/.config/tinyasr/config.toml` | configuration |
| `~/.local/share/tinyasr/history.log` | transcript history (`ts<TAB>lang<TAB>text`) |
| `~/.local/share/tinyasr/serve.log` | daemon warm-up log (preload times, errors) |

## Configuration

Edit `~/.config/tinyasr/config.toml`:

```toml
language = "auto"      # auto | en | sk | ... (must be in an installed pack)
packs = ["en"]        # installed packs
mic = ""               # PulseWire device name, "" = system default
paste = true           # false = clipboard only
threads = 4            # worker threads (0 = single thread, 4 = good default)
daemon = true          # keep models warm in a resident daemon (~150 MB total)
max_seconds = 120      # recording cap in seconds (0 = unlimited)
notify = true          # desktop notification with the transcript
cues = true            # start/stop beeps
```

Change the keybinding in `~/.config/hypr/bindings.lua`
(`o.bind("ALT + X", "TinyASR dictation", "tinyasr-dictate toggle")`).

### Vocabulary (fix recurring mishearings)

Rules are applied after transcription, before the text is typed — the speech
recognizer's blind spots become one-line fixes in
`~/.config/tinyasr/vocab.txt`:

```
JareScripting = transcribing
super whisper = Superwhisper
om archy = Omarchy
```

Literal text, first `=` splits, `#` comments. Every dictation picks up new
rules immediately — no restart needed. This is the same role Superwhisper's
vocabulary plays, minus the phonetic matching.

### Context biasing (fix words at the source)

Where `vocab.txt` patches wrong spellings *after* transcription, biasing tells
the decoder your vocabulary *while it listens* — one word that fails in a
different way every time ("voice-typing" → "worst typing", "wastepping") is
exactly what it solves. In `~/.config/tinyasr/config.toml`:

```toml
bias = "voice-typing, TinyASR, Omarchy, Hyprland, Superwhisper"
# bias_score = 1.5     # strength; engine default when omitted
```

Comma-separated, short and specific (common words are filtered by the engine
automatically). The decoder *prefers* these words when the audio is close but
never forces them — a test bias of unrelated words changed nothing in the
transcript. Set `bias = ""` to disable. Works on the warm path and the cold
CLI alike.

A fresh install ships an Omarchy starter list
(`Omarchy, Hyprland, WirePlumber, Wayland`) — the shared vocabulary of every
Omarchy user — meant to be replaced or extended with your own terms.

## Coexistence with Superwhisper

Out of the box the installer leaves Omarchy's default dictation backend
alone, so both tools coexist:

| Key | Backend after `./install.sh` |
|-----|---------|
| `Alt + X` | TinyASR |
| `Ctrl + Alt + Space`, `Alt + Space`, `Right Alt` | Superwhisper (Omarchy's default) |

**Making TinyASR the default** — any of:

1. the **"Make TinyASR default"** button in the bar popup, or
2. `omarchy default dictation tasr` (CLI), or
3. **Setup ▸ Defaults ▸ Dictation ▸ TinyASR** (menu, installed with the repo)

What happens on the switch (all automatic):

- `Alt + Space` (toggle) and `Right Alt` (push-to-talk) route to TinyASR
- Superwhisper's `Ctrl + Alt + Space` **stops registering on its own** —
  Omarchy only loads `~/.config/superwhisper/shortcuts.lua` while
  Superwhisper *is* the backend, so no conflict can remain
- the popup button additionally stops the Superwhisper service (fully off)

Reverting:

```bash
systemctl --user start superwhisper.service                     # if the button stopped it
omarchy-dictation-use superwhisper && omarchy-restart-hyprctl   # keys + its shortcut back
```

## Adding languages

See [HowToAddLanguage.md](HowToAddLanguage.md) — packs bundle several
languages, so there is a full language → pack table, three ways to install
(one of them: just ask your agent).

## Uninstall

```bash
omarchy-remove-dictation-tasr
```

Removes: the CLI binaries, the `tinyasr` gate symlink, the adapter +
installer + the remover itself, the `Alt + X` keybind block (never your own
binds), the `tasr.panel` bar widget **and** its placement, the Setup/Remove
menu rows, and the default-backend selection *only if it was TinyASR*.

**Kept** (as Superwhisper's remover does): models, config, vocabulary and
history — delete `~/.local/share/tinyasr` and `~/.config/tinyasr` to drop
those too, and `<repo>/vendor/tinyasr` for the engine source.

After removing, pick any backend in **Setup ▸ Defaults ▸ Dictation** to
restore Omarchy's stock dictation keys (no backend selected = stock keys
hidden).

## Credits

- Engine, models: [dkaraush/tinyasr](https://github.com/dkaraush/tinyasr) — Apache-2.0
- Model weights: [TelegramMessenger/TinyASR](https://huggingface.co/TelegramMessenger/TinyASR)
