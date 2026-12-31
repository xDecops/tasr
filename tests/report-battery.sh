#!/bin/bash
# Report-driven fix verification (F2, F8, F11, F21, F3, F7) — sandboxed.
set -uo pipefail
R="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
T="${T:-/tmp/opencode/tinyasr-battery}"
ORIG_HOME="${ORIG_HOME:-$HOME}"   # BEFORE the fake-HOME override below
pass=0; fail=0
ok()   { echo "  ✓ $*"; pass=$((pass+1)); }
bad()  { echo "  ✗ FAIL: $*"; fail=$((fail+1)); }

rm -rf "$T"; mkdir -p "$T/home"
rsync -a --exclude vendor --exclude .git "$R/" "$T/repo/"
export HOME="$T/home"
export XDG_CONFIG_HOME="$T/home/.config"
export XDG_DATA_HOME="$T/home/.local/share"
export XDG_CACHE_HOME="$T/home/.cache"
export PATH="$T/home/.local/bin:$PATH"
# ---------------------------------------------------------------------------
# The LIVE shell is reached over IPC by `omarchy plugin disable/enable` and
# `omarchy bar put` (omarchy-shell shell <cmd>) — $HOME/XDG env does NOT
# isolate it. Incident 2026-12-31: without this stub, the remover section
# disabled the real tasr.panel widget on the running desktop. Stub the
# IPC hub; outputs match omarchy-shell's contracts ("ok", JSON lists).
mkdir -p "$T/stubs"
cat > "$T/stubs/omarchy-shell" <<'STUB'
#!/bin/bash
echo "STUB omarchy-shell $*" >> "${STUB_LOG:-/dev/null}"
case "${2:-}" in
  listPlugins) echo '[]' ;;
  *) echo ok ;;
esac
STUB
chmod +x "$T/stubs/omarchy-shell"
export STUB_LOG="$T/stubs/omarchy-shell.log"
export PATH="$T/stubs:$PATH"
# systemctl and notifications also leave $HOME (make-default stops the
# Superwhisper service and notifies) — stub them the same way; is-active
# always reports "inactive" so no stop is ever attempted against the real one.
cat > "$T/stubs/systemctl" <<'STUB'
#!/bin/bash
echo "STUB systemctl $*" >> "${STUB_LOG:-/dev/null}"
case "$*" in *is-active*) exit 3 ;; esac
exit 0
STUB
cat > "$T/stubs/omarchy-notification-send" <<'STUB'
#!/bin/bash
echo "STUB notify $*" >> "${STUB_LOG:-/dev/null}"
exit 0
STUB
chmod +x "$T/stubs/systemctl" "$T/stubs/omarchy-notification-send"
# ---------------------------------------------------------------------------
ln -s "${CARGO_HOME:-$ORIG_HOME/.cargo}" "$HOME/.cargo"
# rustup proxies resolve toolchains via $HOME/.rustup — point at the real one
# (otherwise "no default toolchain" under the fake HOME)
if [[ -d "$ORIG_HOME/.rustup" ]]; then
  ln -sfn "$ORIG_HOME/.rustup" "$HOME/.rustup"
fi
# Fast path: reuse an existing engine checkout if the source repo has one;
# otherwise the battery exercises the REAL fresh path (clone + pin + build).
if [[ -f "$R/vendor/tinyasr/Cargo.toml" ]]; then
  ln -s "$R/vendor" "$T/repo/vendor"
fi
cd "$T/repo"

echo "== baseline install =="
if ./install.sh >"$T/install1.log" 2>&1; then ok "install exit 0"; else
  bad "install failed"; tail -5 "$T/install1.log"; fi
grep -q "config packs" "$T/install1.log" && ok "F2: packs write-back ran" || bad "F2: no write-back line"

echo "== F8: packs line with a trailing comment =="
sed -i 's/^packs = .*/packs = ["de"]  # my languages/' "$XDG_CONFIG_HOME/tinyasr/config.toml"
if ./install.sh >"$T/install2.log" 2>&1; then ok "F8: comment did not break parse/install"; else
  bad "F8: install died"; tail -3 "$T/install2.log"; fi
grep -q "unknown language" "$T/install2.log" && bad "F8: unknown-language error still present"
[[ -f "$XDG_DATA_HOME/tinyasr/models/fr-de.tzf" ]] && ok "F2: de pack downloaded" || bad "fr-de missing"
grep -q '^packs = \["de"\]$' "$XDG_CONFIG_HOME/tinyasr/config.toml" \
  && ok "F2: config rewritten to packs = [\"de\"] (comment gone)" \
  || bad "config packs line: $(grep '^packs' "$XDG_CONFIG_HOME/tinyasr/config.toml")"

echo "== F11: changing --key replaces the bind =="
./install.sh --key "SUPER + D" >"$T/i3.log" 2>&1
n1=$(grep -c '"TinyASR dictation"' "$XDG_CONFIG_HOME/hypr/bindings.lua")
./install.sh --key "ALT + Y" >"$T/i4.log" 2>&1
if grep -q 'o.bind("ALT + Y", "TinyASR dictation"' "$XDG_CONFIG_HOME/hypr/bindings.lua"; then
  ok "F11: new key written"
else bad "F11: key not replaced"; fi
grep -q 'o.bind("SUPER + D", "TinyASR dictation"' "$XDG_CONFIG_HOME/hypr/bindings.lua" \
  && bad "F11: old key still present" || ok "F11: old key gone"
n2=$(grep -c '"TinyASR dictation"' "$XDG_CONFIG_HOME/hypr/bindings.lua")
[[ "$n1" == "$n2" ]] && ok "F11: exactly one TinyASR bind ($n2)" || bad "bind count $n1 -> $n2"

echo "== F21: hostile --key rejected =="
if ./install.sh --key 'BAD "KEY"' >"$T/i5.log" 2>&1; then
  bad "F21: hostile key accepted"
else
  grep -q "must not contain" "$T/i5.log" && ok "F21: rejected with message" || bad "F21: rejected but no message"
fi

echo "== R2-A: make-default vs legacy backend value =="
mkdir -p "$XDG_CONFIG_HOME/omarchy/defaults"
echo "tinyasr" > "$XDG_CONFIG_HOME/omarchy/defaults/dictation"
out=$(tinyasr-dictate make-default 2>"$T/r2a.err"); rc=$?
newval=$(cat "$XDG_CONFIG_HOME/omarchy/defaults/dictation" 2>/dev/null)
if [[ $rc -eq 0 && "$newval" == "tasr" ]] \
   && jq -e '.actions | index("backend→tasr")' <<<"$out" >/dev/null 2>&1; then
  ok "R2-A: legacy tinyasr normalized to tasr"
else
  bad "R2-A: rc=$rc value='$newval' out=$out err=$(head -1 "$T/r2a.err" 2>/dev/null)"
fi
echo "tasr" > "$XDG_CONFIG_HOME/omarchy/defaults/dictation"
out=$(tinyasr-dictate make-default 2>/dev/null)
acts=$(jq -c '.actions' <<<"$out" 2>/dev/null)
[[ "$acts" == "[]" ]] && ok "R2-A: already-tasr is a clean no-op" \
  || bad "R2-A: pointlessly re-switched (actions=$acts)"

echo "== R2-B: legacy dpad.tinyasr plugin cleaned by install =="
mkdir -p "$XDG_CONFIG_HOME/omarchy/plugins/dpad.tinyasr"
printf '{\n  "schemaVersion": 1\n}\n' > "$XDG_CONFIG_HOME/omarchy/plugins/dpad.tinyasr/manifest.json"
python3 - "$XDG_CONFIG_HOME/omarchy/shell.json" <<'PY'
import json, os, sys
p = sys.argv[1]
d = {}
if os.path.exists(p) and os.path.getsize(p):
    d = json.load(open(p))
bar = d.setdefault("bar", {})
def seed(o):
    if isinstance(o, list):
        if o and isinstance(o[0], dict) and "id" in o[0]:
            o.append({"id": "dpad.tinyasr"}); return True
        return any(seed(x) for x in o)
    if isinstance(o, dict):
        return any(seed(v) for v in o.values())
    return False
if not seed(bar):
    bar.setdefault("sections", []).append(
        {"id": "right", "widgets": [{"id": "dpad.tinyasr"}]})
json.dump(d, open(p, "w"), indent=2)
open(p, "a").write("\n")
PY
if ./install.sh >"$T/r2b.log" 2>&1; then
  [[ ! -d "$XDG_CONFIG_HOME/omarchy/plugins/dpad.tinyasr" ]] \
    && ok "R2-B: legacy plugin dir removed" || bad "R2-B: legacy dir remains"
  grep -q '"dpad.tinyasr"' "$XDG_CONFIG_HOME/omarchy/shell.json" 2>/dev/null \
    && bad "R2-B: legacy placement remains" || ok "R2-B: legacy placement cleaned"
  grep -q "legacy plugin id" "$T/r2b.log" \
    && ok "R2-B: install reported the cleanup" || bad "R2-B: no cleanup log line"
else
  bad "R2-B: install failed"; tail -3 "$T/r2b.log"
fi

echo "== R2-C: --langs unions with installed packs =="
sed -i 's/^packs = .*/packs = ["en"]/' "$XDG_CONFIG_HOME/tinyasr/config.toml"
if ./install.sh --langs de >"$T/r2c.log" 2>&1; then
  got=$(grep '^packs' "$XDG_CONFIG_HOME/tinyasr/config.toml")
  [[ "$got" == 'packs = ["en","de"]' ]] \
    && ok "R2-C: --langs de yields [\"en\",\"de\"] (en survived)" \
    || bad "R2-C: got: $got"
  [[ -f "$XDG_DATA_HOME/tinyasr/models/en-es-it-pt.tzf" ]] \
    && ok "R2-C: en pack still on disk and listed" || bad "R2-C: en pack lost"
else
  bad "R2-C: install --langs de failed"; tail -3 "$T/r2c.log"
fi

echo "== F7: menu rows on a fresh home =="
if [[ -f "$XDG_CONFIG_HOME/omarchy/extensions/omarchy-menu.jsonc" ]]; then
  grep -q '"setup.default.dictation.tasr"' "$XDG_CONFIG_HOME/omarchy/extensions/omarchy-menu.jsonc" \
    && ok "F7: setup row present" || bad "F7: setup row missing"
  grep -q '"setup.default.dictation.tinyasr"' "$XDG_CONFIG_HOME/omarchy/extensions/omarchy-menu.jsonc" \
    && bad "F7: legacy pre-rename row not purged" || ok "F7: legacy rows purged"
  sed '/^\s*\/\//d' "$XDG_CONFIG_HOME/omarchy/extensions/omarchy-menu.jsonc" | jq . >/dev/null 2>&1 \
    && ok "F7: menu jsonc still valid JSON" || bad "F7: menu file invalid"
else bad "F7: menu file never created"; fi

echo "== F3: remover spares unrelated user binds =="
echo 'o.bind("SUPER + Q", "User thing", "echo hi")' >> "$XDG_CONFIG_HOME/hypr/bindings.lua"
if bash "$R/scripts/omarchy-remove-dictation-tasr" >"$T/rm.log" 2>&1; then
  ok "remover exit 0"
else bad "remover failed"; tail -3 "$T/rm.log"; fi
grep -q 'o.bind("SUPER + Q"' "$XDG_CONFIG_HOME/hypr/bindings.lua" \
  && ok "F3: user bind SURVIVED" || bad "F3: user bind deleted"
grep -q '"TinyASR dictation"' "$XDG_CONFIG_HOME/hypr/bindings.lua" \
  && bad "F3: our bind still present" || ok "F3: our bind removed"
grep -q "^-- TinyASR local dictation" "$XDG_CONFIG_HOME/hypr/bindings.lua" \
  && bad "F3: our comment still present" || ok "F3: our comment removed"
[[ -d "$XDG_CONFIG_HOME/omarchy/plugins/tasr.panel" ]] \
  && bad "F4: plugin dir left behind" || ok "F4: plugin dir removed"
grep -q '"tasr.panel"' "$XDG_CONFIG_HOME/omarchy/shell.json" 2>/dev/null \
  && bad "F4: bar placement left in shell.json" || ok "F4: bar placement removed"

echo "== F1: fresh sparse engine clone (no vendor, network) =="
F1D="$T/f1"; rm -rf "$F1D"
if git clone -q --depth 1 --filter=blob:none --sparse \
     https://github.com/dkaraush/tinyasr "$F1D" 2>/dev/null \
   && git -C "$F1D" sparse-checkout set src include 2>/dev/null; then
  sz=$(du -sk "$F1D" | cut -f1)
  if [[ -f "$F1D/Cargo.toml" && -d "$F1D/src" && -d "$F1D/include" \
        && ! -e "$F1D/models" && "$sz" -lt 200000 ]]; then
    ok "F1: sparse tree ${sz}K (limit 200000K), models excluded"
  else
    bad "F1: tree wrong or oversized (${sz}K, models present?)"
  fi
else
  bad "F1: sparse clone failed"
fi
rm -rf "$F1D"

echo "== F9: corrupt model download must abort the install =="
M="$XDG_DATA_HOME/tinyasr/models"
mkdir -p "$M"
rm -f "$M/fr-de.tzf"
head -c 200 /dev/urandom > "$M/fr-de.tzf.gz"   # corrupt but present: fetch skips it
if ./install.sh >"$T/i9.log" 2>&1; then
  bad "F9: install succeeded on a corrupt .gz"
else
  grep -q "decompression failed" "$T/i9.log" \
    && ok "F9: aborted with a clear message" \
    || bad "F9: died without the decompression message"
fi
rm -f "$M/fr-de.tzf.gz"

echo "== F17: stale recorder PID reused by another process =="
echo 1 > "$XDG_DATA_HOME/tinyasr/recorder.pid"   # PID 1 is alive but is not pw-record
ph=$(tinyasr-dictate status | jq -r .phase 2>/dev/null)
[[ "$ph" == "idle" ]] && ok "F17: stale PID ignored (status=idle)" \
  || bad "F17: reported phase=$ph for a reused PID"
rm -f "$XDG_DATA_HOME/tinyasr/recorder.pid"

echo "== F19: non-WAV input carries the ffmpeg hint =="
ffmpeg -y -loglevel error -f lavfi -i "sine=frequency=440:duration=1" "$T/t.mp3"
err=$(tinyasr-transcribe "$T/t.mp3" 2>&1); rc=$?
if [[ $rc -ne 0 && "$err" == *"ffmpeg -i"* ]]; then
  ok "F19: rc=$rc with conversion hint"
else
  bad "F19: rc=$rc, output: $err"
fi

echo "== shell IPC isolation =="
if [[ -s "$T/stubs/omarchy-shell.log" ]]; then
  ok "all shell IPC hit the stub ($(wc -l < "$T/stubs/omarchy-shell.log") calls) — live shell untouched"
else
  ok "no shell IPC occurred this run"
fi

echo
echo "RESULT: $pass passed, $fail failed"
[[ $fail -eq 0 ]]
