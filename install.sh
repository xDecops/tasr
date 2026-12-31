#!/usr/bin/env bash
# install.sh — build and install TinyASR dictation for Omarchy.
#
#   ./install.sh                    install/update with languages from config (default: en)
#   ./install.sh --langs de,en      install/update with specific languages
#   ./install.sh --key "ALT + X"    choose the dictation keybind
#   ./install.sh --no-keybind       don't touch ~/.config/hypr/bindings.lua
#   ./install.sh --rebuild          rebuild the engine even if present
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN_DIR="$HOME/.local/bin"
DATA_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/tinyasr"
MODELS="$DATA_DIR/models"
CFG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/tinyasr"
CFG="$CFG_DIR/config.toml"
VENDOR="$REPO_DIR/vendor/tinyasr"
HF="https://huggingface.co/TelegramMessenger/TinyASR/resolve/main/models"

LANGS=""
KEYBIND="ALT + X"
WANT_KEYBIND=true
REBUILD=false

# language -> pack file stem (see HowToAddLanguage.md for the full table)
pack_for() {
  case "$1" in
    en|es|it|pt)                echo en-es-it-pt ;;
    sk|pl|cs)                   echo pl-cs-sk ;;
    fr|de)                      echo fr-de ;;
    ru|uk)                      echo en-ru-uk ;;
    fa)                         echo fa ;;
    nl|sv|no|da|is|af)          echo nl-sv-no-da-is-af ;;
    bg|sr|hr|bs|sl|mk)          echo bg-sr-hr-bs-sl-mk ;;
    hu|fi|et)                   echo hu-fi-et ;;
    lt|lv)                      echo lt-lv ;;
    ro|sq)                      echo ro-sq ;;
    tr|az)                      echo tr-az ;;
    ka|hy)                      echo ka-hy ;;
    kk|ky)                      echo kk-ky ;;
    ta|te|kn|ml)                echo ta-te-kn-ml ;;
    gu|bn|pa|si|or|as)          echo gu-bn-pa-si-or-as ;;
    hi|mr|ur)                   echo hi-mr-ur ;;
    id|ms)                      echo id-ms ;;
    th|lo)                      echo th-lo ;;
    ar|he|el|am|be|mn|my|vi|zh|ja|ko|uz|ku|tg|tk|yue) echo "$1" ;;
    tt|ba)                      echo tt-ba ;;
    *) return 1 ;;
  esac
}

while (($#)); do
  case "$1" in
    --langs)    LANGS="${2:?--langs needs a value}"; shift 2 ;;
    --key)      KEYBIND="${2:?--key needs a value}"; shift 2 ;;
    --no-keybind) WANT_KEYBIND=false; shift ;;
    --rebuild)  REBUILD=true; shift ;;
    -h|--help)  sed -n '2,8p' "$0"; exit 0 ;;
    *) echo "unknown option: $1 (see --help)" >&2; exit 2 ;;
  esac
done

say() { printf '\033[1;36m▸\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m✗\033[0m %s\n' "$*" >&2; exit 1; }

# --key is interpolated into Lua: reject characters that could break bindings.lua
if [[ "$KEYBIND" == *\"* || "$KEYBIND" == *\\* || "$KEYBIND" == *"&"* || "$KEYBIND" == *$'\n'* ]]; then
  die "--key must not contain double quotes, backslashes, ampersands or newlines"
fi

# one install at a time (concurrent runs used to race on models/scripts)
mkdir -p "${XDG_CACHE_HOME:-$HOME/.cache}"
exec 9> "${XDG_CACHE_HOME:-$HOME/.cache}/omarchy-tinyasr-install.lock"
flock -w 15 9 || die "another install is already running"

# 1. dependencies ------------------------------------------------------------
missing=()
for cmd in gcc curl git ffmpeg jq pw-record wtype python3 wl-copy pw-play; do
  command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
done
((${#missing[@]} == 0)) || die "missing dependencies: ${missing[*]}  (omarchy pkg add ${missing[*]})"

# 2. rust toolchain (trusted package manager — no download-and-execute) -----
if ! command -v cargo >/dev/null 2>&1 && [[ ! -x "$HOME/.cargo/bin/cargo" ]]; then
  die "Rust toolchain missing — install it with your package manager first, e.g.: omarchy pkg add rust   (any cargo/rustc works, rustup too if you set it up yourself)"
fi
export PATH="$HOME/.cargo/bin:$PATH"
command -v cargo >/dev/null 2>&1 || die "cargo not on PATH after install"

# 3. engine source (sparse: only src/include/root files — ~MB, not GB; the
#    upstream repo checks 1.3 GB of model files into git, but models come
#    from HuggingFace below, so a full clone is pure waste) -----------------
# Pinned upstream commit — security baseline: the full 40-character SHA is
# required BEFORE anything is fetched, the tree is checked out DETACHED, and
# HEAD is asserted before cargo ever runs. To update the engine: bump this
# SHA, then ./install.sh --rebuild.
TINYASR_SHA="c2e03f26442ab2e4b9e14c3919a85eede2f86d84"
[[ "$TINYASR_SHA" =~ ^[0-9a-f]{40}$ ]] \
  || die "TINYASR_SHA must be the full 40-character commit SHA"

fetch_pinned() { # fetch ONLY the pinned commit into an existing git dir
  git -C "$1" fetch -q --filter=blob:none --depth 1 origin "$TINYASR_SHA" \
    || die "cannot fetch pinned engine commit $TINYASR_SHA (network? upstream rewrote history? bump TINYASR_SHA)"
  git -C "$1" checkout -q --detach FETCH_HEAD \
    || die "cannot check out pinned engine commit $TINYASR_SHA"
}

if [[ ! -f "$VENDOR/Cargo.toml" ]]; then
  rm -rf "$VENDOR"   # interrupted clone or broken tree (F22)
  say "fetching tinyasr source @ ${TINYASR_SHA:0:7} (exact commit, sparse, few MB)"
  mkdir -p "$VENDOR"
  git -C "$VENDOR" init -q
  git -C "$VENDOR" remote add origin https://github.com/dkaraush/tinyasr
  fetch_pinned "$VENDOR"
  git -C "$VENDOR" sparse-checkout set --cone src include
fi

# Enforce the pin on every run (covers pre-pin installs too), detached
if [[ -f "$VENDOR/Cargo.toml" && -d "$VENDOR/.git" ]]; then
  current_sha="$(git -C "$VENDOR" rev-parse HEAD 2>/dev/null || true)"
  if [[ -n "$current_sha" && "$current_sha" != "$TINYASR_SHA" ]]; then
    say "pinning engine to ${TINYASR_SHA:0:7} (detached)"
    fetch_pinned "$VENDOR"
  fi
  verified="$(git -C "$VENDOR" rev-parse HEAD 2>/dev/null || true)"
  [[ "$verified" == "$TINYASR_SHA" ]] \
    || die "engine HEAD ($verified) is not the pinned commit ($TINYASR_SHA) — refusing to build"
fi

# 4. build static library ----------------------------------------------------
if [[ ! -f "$VENDOR/target/release/libtinyasr.a" || "$REBUILD" == true ]]; then
  say "building tinyasr (cargo, release, c-api)"
  (cd "$VENDOR" && cargo build --release --features c-api)
fi

# 5. build + install our CLI -------------------------------------------------
mkdir -p "$BIN_DIR"
say "building tinyasr-transcribe"
gcc -O2 -o "$BIN_DIR/tinyasr-transcribe" "$REPO_DIR/engine/tinyasr-transcribe.c" \
  -I "$VENDOR/include" "$VENDOR/target/release/libtinyasr.a" -lm -lpthread -ldl
chmod +x "$BIN_DIR/tinyasr-transcribe"

# 6. scripts + Omarchy integration -------------------------------------------
say "installing scripts to $BIN_DIR"
install -m755 "$REPO_DIR/scripts/tinyasr-dictate" "$BIN_DIR/tinyasr-dictate"
for f in omarchy-dictation-tasr omarchy-install-dictation-tasr omarchy-remove-dictation-tasr; do
  if [[ -f "$REPO_DIR/scripts/$f" ]]; then
    install -m755 "$REPO_DIR/scripts/$f" "$BIN_DIR/$f"
  fi
done
# pre-rename leftovers (the backend used to be called tinyasr)
rm -f "$BIN_DIR/omarchy-dictation-tinyasr" "$BIN_DIR/omarchy-install-dictation-tinyasr" \
      "$BIN_DIR/omarchy-remove-dictation-tinyasr"
# The backend is called `tasr`: Omarchy's gate check o.cmd_missing("tasr") is
# satisfied by the `tasr` command itself (also your short transcribe alias);
# `tinyasr` stays as a compatibility alias.
ln -sf tinyasr-transcribe "$BIN_DIR/tasr"
ln -sf tinyasr-transcribe "$BIN_DIR/tinyasr"

# 7. config ------------------------------------------------------------------
mkdir -p "$CFG_DIR"
printf '%s\n' "$REPO_DIR" > "$CFG_DIR/install-path"   # how omarchy-install-dictation-tasr finds us
if [[ ! -f "$CFG" ]]; then
  say "writing default config to $CFG"
  cp "$REPO_DIR/config/config.toml" "$CFG"
fi
if [[ ! -f "$CFG_DIR/vocab.txt" && -f "$REPO_DIR/config/vocab.txt" ]]; then
  cp "$REPO_DIR/config/vocab.txt" "$CFG_DIR/vocab.txt"
fi

# 8. language resolution ------------------------------------------------------
# --langs ADDS to what config.toml already lists (union — an installed `en`
# never silently disappears because you ran --langs de; R2-C). Without
# --langs, the config list alone is used. Unknown codes in --langs abort;
# unknown codes already sitting in config are skipped with a note.
if [[ -z "$LANGS" ]]; then
  LANGS="$(sed -n 's/^packs[[:space:]]*=[[:space:]]*//p' "$CFG" | sed 's/#.*//' \
    | tr -d '[]\"'"'"' ' || true)"
  LANGS="${LANGS:-en}"
fi

# 9. models: download + decompress -------------------------------------------
mkdir -p "$MODELS"
declare -A NEED=()
declare -A SEEN=()
CODES=()

add_code() { # add_code <requested|config> <code>
  local src="$1" code="$2" stem
  if stem="$(pack_for "$code")"; then
    NEED["$stem"]=1
    if [[ -z "${SEEN[$code]+x}" ]]; then SEEN[$code]=1; CODES+=("$code"); fi
  elif [[ "$src" == requested ]]; then
    die "unknown language '$code' (see HowToAddLanguage.md)"
  else
    say "note: ignoring unknown language '$code' found in the existing config"
  fi
}

# union base: whatever config.toml already has (even when --langs is given)
if [[ -f "$CFG" ]]; then
  cfg_codes="$(sed -n 's/^packs[[:space:]]*=[[:space:]]*//p' "$CFG" | sed 's/#.*//' \
    | tr -d '[]\"'"'"' ' || true)"
  if [[ -n "$cfg_codes" ]]; then
    IFS=',' read -ra _cc <<<"$cfg_codes"
    for c in "${_cc[@]}"; do
      c="${c// /}"
      [[ -z "$c" ]] && continue
      add_code config "$c"
    done
  fi
fi

IFS=',' read -ra _langs <<<"$LANGS"
for lang in "${_langs[@]}"; do
  lang="${lang// /}"
  [[ -z "$lang" ]] && continue
  add_code requested "$lang"
done
((${#NEED[@]} > 0)) || die "no languages resolved from: $LANGS"

fetch() { # fetch <file>
  local f="$1"
  [[ -f "$MODELS/$f" ]] && return 0
  say "downloading $f"
  curl -fsSL --retry 3 -o "$MODELS/$f.part" "$HF/$f" && mv "$MODELS/$f.part" "$MODELS/$f"
}

for stem in "${!NEED[@]}"; do fetch "$stem.tzf.gz"; done
fetch silero_vad.onnx.gz
fetch tinylid.bin.gz
fetch tinypar.tpar.gz

for g in "$MODELS"/*.gz; do
  out="${g%.gz}"
  if [[ ! -f "$out" ]]; then
    say "decompressing $(basename "$out")"
    if ! gunzip -c "$g" > "$out.tmp" || [[ ! -s "$out.tmp" ]]; then
      rm -f "$out.tmp"
      die "decompression failed for $(basename "$g") — delete it and re-run to re-download"
    fi
    mv "$out.tmp" "$out"
  fi
done
touch "$MODELS/.ready"

# keep config's `packs` in sync with what is actually on disk — the popup's
# language segment and the daemon preload both read it (F2)
packs_json="$(printf '"%s",' "${CODES[@]}")"
packs_json="[${packs_json%,}]"
if grep -q '^packs[[:space:]]*=' "$CFG" 2>/dev/null; then
  sed -i "s|^packs[[:space:]]*=.*|packs = $packs_json|" "$CFG"
else
  printf 'packs = %s\n' "$packs_json" >> "$CFG"
fi
say "config packs: $packs_json"

# 10. keybind ----------------------------------------------------------------
BINDINGS="${XDG_CONFIG_HOME:-$HOME/.config}/hypr/bindings.lua"
if [[ "$WANT_KEYBIND" == true ]]; then
  mkdir -p "${BINDINGS%/*}"
  touch "$BINDINGS"
  if grep -q '"TinyASR dictation"' "$BINDINGS" 2>/dev/null; then
    # F11: a changed --key replaces our line instead of being silently ignored
    say "updating keybind to: $KEYBIND"
    sed -i "s|^o\.bind(\"[^\"]*\", \"TinyASR dictation\".*|o.bind(\"$KEYBIND\", \"TinyASR dictation\", \"tinyasr-dictate toggle\")|" "$BINDINGS"
  else
    say "adding keybind: $KEYBIND"
    cat >> "$BINDINGS" <<EOF

-- TinyASR local dictation (offline STT, installed by tasr)
o.bind("$KEYBIND", "TinyASR dictation", "tinyasr-dictate toggle")
EOF
  fi
  command -v hyprctl >/dev/null 2>&1 && hyprctl reload >/dev/null 2>&1 || true
fi

# 11. bar panel ----------------------------------------------------------------
# Marketplace layout: the repository ROOT is the plugin (manifest.json lives
# here) — deploy copies just the plugin files; if this repo already IS the
# plugin directory (installed via `omarchy plugin add`), it is in place.
# Also drop the pre-marketplace plugin id, if an old install left one (R2-B).
LEGACY_DST="${XDG_CONFIG_HOME:-$HOME/.config}/omarchy/plugins/dpad.tinyasr"
if [[ -d "$LEGACY_DST" ]]; then
  say "removing legacy plugin id (dpad.tinyasr)"
  if command -v omarchy >/dev/null 2>&1; then
    omarchy plugin disable dpad.tinyasr >/dev/null 2>&1 || true   # live-shell IPC; stubbed in tests
  fi
  rm -rf "$LEGACY_DST"
  _sj="${XDG_CONFIG_HOME:-$HOME/.config}/omarchy/shell.json"
  if [[ -f "$_sj" ]] && grep -q '"dpad.tinyasr"' "$_sj"; then
    _tmp="$_sj.tmp.$$"
    if jq '.bar |= walk(if type == "array"
          then map(select(.id? != "dpad.tinyasr")) else . end)' "$_sj" > "$_tmp" 2>/dev/null; then
      chmod --reference="$_sj" "$_tmp" 2>/dev/null || true
      mv "$_tmp" "$_sj"
    else
      rm -f "$_tmp"
    fi
  fi
fi
PLUGIN_DST="${XDG_CONFIG_HOME:-$HOME/.config}/omarchy/plugins/tasr.panel"
if [[ -f "$REPO_DIR/manifest.json" ]]; then
  say "deploying bar plugin (tasr.panel)"
  if [[ "$REPO_DIR" != "$PLUGIN_DST" ]]; then
    rm -rf "$PLUGIN_DST"
    mkdir -p "$PLUGIN_DST"
    cp -r "$REPO_DIR/manifest.json" "$REPO_DIR/BarWidget.qml" "$REPO_DIR/i18n" "$PLUGIN_DST/"
  fi
  if command -v omarchy >/dev/null 2>&1; then
    omarchy plugin validate "$PLUGIN_DST" >/dev/null 2>&1 \
      || say "plugin validation reported issues (omarchy plugin validate $PLUGIN_DST)"
    omarchy bar put tasr.panel --section right >/dev/null 2>&1 || true
  fi
fi

# 12. Setup/Remove menu rows (user-level menu extension, hot-reloads) --------
MENU="${XDG_CONFIG_HOME:-$HOME/.config}/omarchy/extensions/omarchy-menu.jsonc"
say "installing menu rows (Setup ▸ Defaults ▸ TASR, Remove ▸ Dictation ▸ TASR)"
python3 - "$MENU" <<'PYEOF'
import sys, os, re
path = sys.argv[1]
os.makedirs(os.path.dirname(path), exist_ok=True)
if not os.path.exists(path) or not os.path.getsize(path):
    open(path, "w", encoding="utf-8").write("{\n}\n")
src = open(path, encoding="utf-8").read()
# drop rows from the pre-rename backend (backend was called tinyasr)
lines = src.splitlines(keepends=True)
kept = [l for l in lines
        if '"setup.default.dictation.tinyasr"' not in l
        and '"remove.dictation.tinyasr"' not in l]
purged = len(kept) != len(lines)
src = "".join(kept)
if "setup.default.dictation.tasr" in src:
    if purged:
        open(path, "w", encoding="utf-8").write(src)
    sys.exit(0)
icon = "\uf36c"  # fallback: md-microphone
try:
    default = open("/usr/share/omarchy/default/omarchy/omarchy-menu.jsonc", encoding="utf-8").read()
    m = re.search(r'"setup\.default\.dictation\.hex": \{"icon":"([^"]*)"', default)
    if m:
        icon = m.group(1)
except OSError:
    pass
entries = (
    '  "setup.default.dictation.tasr": {"icon":"%s","label":"TASR",'
    '"checked":"[[ \\"$(omarchy-default-dictation)\\" == \\"tasr\\" ]]",'
    '"action":"omarchy-default-dictation tasr"},\n'
    '  "remove.dictation.tasr": {"icon":"%s","label":"TASR",'
    '"when":"[[ -x $HOME/.local/bin/omarchy-remove-dictation-tasr ]]",'
    '"action":"omarchy-launch-floating-terminal-with-presentation omarchy-remove-dictation-tasr"}\n'
) % (icon, icon)
lines = src.splitlines(keepends=True)
inserted = False
for i in range(len(lines) - 1, -1, -1):
    if lines[i].strip() == "}":
        lines.insert(i, entries)
        inserted = True
        break
if not inserted:
    lines = ["{\n", src, entries, "}\n"]
open(path, "w", encoding="utf-8").write("".join(lines))
PYEOF

# 13. verify -----------------------------------------------------------------
say "verifying install"
"$BIN_DIR/tinyasr-transcribe" --help >/dev/null 2>&1
printf 'tinyasr-dictate status: '
"$BIN_DIR/tinyasr-dictate" status

KEY_LINE="${WANT_KEYBIND#true}"; [[ "$WANT_KEYBIND" == true ]] && KEY_LINE="$KEYBIND (bindings.lua)" || KEY_LINE="(disabled)"
cat <<EOF

$(printf '\033[1;32m✓ installed\033[0m')
  languages : $(echo "$LANGS" | tr ',' ' ')
  models    : $MODELS
  config    : $CFG
  keybind   : $KEY_LINE
  test      : see README "Test it without the microphone"
  dictate   : press ${KEYBIND:-your key} and speak
EOF
