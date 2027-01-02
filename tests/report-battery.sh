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
# Recorder stubs: the battery must never touch a real microphone.
#  - default: writes the requested file, dies on SIGTERM (normal recorder)
#  - PW_STUB_HOSTILE=1: ignores SIGTERM — only SIGKILL ends it (reviewer D)
cat > "$T/stubs/pw-record" <<'STUB'
#!/bin/bash
echo "STUB pw-record $*" >> "${STUB_LOG:-/dev/null}"
out="${@: -1}"
printf 'RIFF-stub-recording' > "$out" 2>/dev/null || true
if [[ -n "${PW_STUB_HOSTILE:-}" ]]; then trap '' TERM; fi
while true; do sleep 0.05; done
STUB
cat > "$T/stubs/pw-play" <<'STUB'
#!/bin/bash
echo "STUB pw-play $*" >> "${STUB_LOG:-/dev/null}"
exit 0
STUB
chmod +x "$T/stubs/pw-record" "$T/stubs/pw-play"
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
vsz=$(du -sk "$T/repo/vendor/tinyasr" 2>/dev/null | cut -f1)
[[ -n "$vsz" && "$vsz" -lt 200000 ]] \
  && ok "R2-D: fresh engine checkout ${vsz}K (<200000K)" \
  || bad "R2-D: vendor is ${vsz:-missing}K — dense checkout"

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

echo "== A: vendor bytes must equal the pin =="
if [[ -f "$T/repo/vendor/tinyasr/src/lib.rs" && -d "$T/repo/vendor/tinyasr/.git" ]]; then
  echo '// tamper' >> "$T/repo/vendor/tinyasr/src/lib.rs"
  if ./install.sh --rebuild >"$T/ia.log" 2>&1; then
    grep -q "local modifications" "$T/ia.log" \
      && ok "A1: dirty vendor auto-restored, then built" \
      || bad "A1: built without reporting the restore"
  else
    grep -q "not clean\|refusing" "$T/ia.log" \
      && ok "A1: dirty vendor refused" \
      || bad "A1: wrong failure: $(tail -2 "$T/ia.log")"
  fi
  git -C "$T/repo/vendor/tinyasr" status --porcelain --untracked-files=no 2>/dev/null | grep -q . \
    && bad "A1: tamper still present after install" || ok "A1: worktree clean afterwards"
  PIN_SHA=$(sed -n 's/^TINYASR_SHA="\([0-9a-f]\{40\}\)"/\1/p' install.sh)
  rm -rf "$T/repo/vendor/tinyasr/.git"
  if ./install.sh >"$T/ia2.log" 2>&1; then
    h=$(git -C "$T/repo/vendor/tinyasr" rev-parse HEAD 2>/dev/null)
    [[ -n "$h" && "$h" == "$PIN_SHA" ]] \
      && ok "A2: .git-less vendor refetched by SHA, HEAD verified" \
      || bad "A2: HEAD=$h want=$PIN_SHA"
  else
    bad "A2: install failed after refetch: $(tail -2 "$T/ia2.log")"
  fi
else
  bad "A: battery vendor missing — cannot run A tests"
fi

echo "== B: model integrity pins (self-healing) =="
M="$XDG_DATA_HOME/tinyasr/models"
MANI="$T/repo/config/models.sha256"
if [[ ! -f "$MANI" ]]; then
  bad "B: manifest config/models.sha256 missing"
else
  # B1: corrupt pre-existing .gz → must be re-challenged, healed, re-pinned
  head -c 4096 /dev/urandom | gzip > "$M/tinypar.tpar.gz"
  rm -f "$M/tinypar.tpar"
  if ./install.sh >"$T/ib1.log" 2>&1; then
    grep -q "failed its checksum" "$T/ib1.log" \
      && ok "B1: corrupt existing .gz re-challenged + healed" \
      || bad "B1: healed silently (no log)"
    want=$(awk '$2=="tinypar.tpar.gz"{print $1}' "$MANI")
    got=$(sha256sum "$M/tinypar.tpar.gz" | cut -d' ' -f1)
    [[ "$got" == "$want" ]] && ok "B1: healed bytes match the pin" || bad "B1: file still corrupt"
    [[ -f "$M/.ready" ]] && ok "B1: .ready only after verification" || bad "B1: .ready withheld"
  else
    bad "B1: install died despite self-heal: $(grep -m1 -E 'checksum|download' "$T/ib1.log" || tail -2 "$T/ib1.log")"
  fi
  # B2: corrupt extracted file → regenerated from the verified .gz
  echo "truncated-garbage" > "$M/tinypar.tpar"
  if ./install.sh >"$T/ib2.log" 2>&1; then
    grep -q "failed its checksum" "$T/ib2.log" \
      && ok "B2: corrupt extracted file regenerated" || bad "B2: no regeneration log"
    want=$(awk '$2=="tinypar.tpar"{print $1}' "$MANI")
    got=$(sha256sum "$M/tinypar.tpar" | cut -d' ' -f1)
    [[ "$got" == "$want" ]] && ok "B2: regenerated bytes match the pin" || bad "B2: file still corrupt"
  else
    bad "B2: install died: $(tail -2 "$T/ib2.log")"
  fi
  # B3: corrupt .gz AND unreachable CDN → hard abort, nothing claimed ready
  cat > "$T/stubs/curl" <<'STUB'
#!/bin/bash
case "$*" in *huggingface*) echo "curl: simulated network failure" >&2; exit 22 ;; esac
exec /usr/bin/curl "$@"
STUB
  chmod +x "$T/stubs/curl"
  head -c 2048 /dev/urandom | gzip > "$M/tinypar.tpar.gz"
  rm -f "$M/tinypar.tpar" "$M/.ready"
  if ./install.sh >"$T/ib3.log" 2>&1; then
    bad "B3: install succeeded with a corrupt model and no CDN"
  else
    grep -q "download failed or oversized\|checksum mismatch" "$T/ib3.log" \
      && ok "B3: refuses unverifiable bytes (clear error)" \
      || bad "B3: unclear failure: $(tail -2 "$T/ib3.log")"
    [[ ! -f "$M/.ready" ]] && ok "B3: .ready withheld on failure" \
      || bad "B3: .ready written despite failure"
  fi
  rm -f "$T/stubs/curl" "$M/tinypar.tpar.gz"
fi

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

echo "== C: speech data is owner-only (umask 077 + tightening) =="
share="$XDG_DATA_HOME/tinyasr"
# B3 deliberately left the model state unpinned/absent (that's its assertion);
# restore a healthy install first so this section measures modes, not B3's wake.
./install.sh >"$T/ic-restore.log" 2>&1 || bad "C: restore install failed"
tinyasr-dictate start >/dev/null 2>&1 && ok "C: recording started (stub mic)" || bad "C: start failed"
sleep 0.3
tinyasr-dictate stop >/dev/null 2>&1 || true    # stub wav → engine error path; nothing typed
m=$(stat -c %a "$share" 2>/dev/null || echo missing)
[[ "$m" == "700" ]] && ok "C: share dir 700" || bad "C: share dir=$m"
for f in state.json recording.wav; do
  fm=$(stat -c %a "$share/$f" 2>/dev/null || echo missing)
  [[ "$fm" == "600" ]] && ok "C: $f 600" || bad "C: $f=$fm"
done
cm=$(stat -c %a "$XDG_CONFIG_HOME/tinyasr/config.toml" 2>/dev/null || echo missing)
[[ "$cm" == "600" ]] && ok "C: config.toml 600" || bad "C: config.toml=$cm"
if [[ -e "$share/history.log" ]]; then
  hm=$(stat -c %a "$share/history.log")
  [[ "$hm" == "600" ]] && ok "C: history.log 600" || bad "C: history.log=$hm"
else
  ok "C: history.log not created yet (no successful transcription)"
fi
# upgrade path: loosen files behind, run the tools, perms must come back
chmod 644 "$XDG_CONFIG_HOME/tinyasr/config.toml" "$share/state.json" 2>/dev/null || true
./install.sh >"$T/ic.log" 2>&1
tinyasr-dictate refresh >/dev/null 2>&1 || true
c2=$(stat -c %a "$XDG_CONFIG_HOME/tinyasr/config.toml" 2>/dev/null)
s2=$(stat -c %a "$share/state.json" 2>/dev/null)
[[ "$c2" == "600" && "$s2" == "600" ]] \
  && ok "C: pre-existing loose files re-tightened ($c2/$s2)" \
  || bad "C: no tightening (config=$c2 state=$s2)"

echo "== D: idle is claimed only after the recorder is provably gone =="
PW_STUB_HOSTILE=1 tinyasr-dictate start >/dev/null 2>&1 || bad "D: start failed"
sleep 0.3
pgrep -f "stubs/pw-record" >/dev/null || bad "D: hostile recorder not running"
tinyasr-dictate stop >/dev/null 2>&1 || true   # must TERM → poll → KILL → confirm
jq -e '.phase == "idle"' "$share/state.json" >/dev/null 2>&1 \
  && ok "D: state.json says idle" || bad "D: state never went idle"
if pgrep -f "stubs/pw-record" >/dev/null 2>&1; then
  bad "D: IDLE WHILE THE RECORDER IS STILL ALIVE (finding reproduced)"
  pkill -9 -f "stubs/pw-record" || true
else
  ok "D: idle ⇒ recorder dead (KILL escalation + confirmation)"
fi

echo "== D2: max_seconds watchdog ends an abandoned recording =="
sed -i 's/^max_seconds = .*/max_seconds = 1/' "$XDG_CONFIG_HOME/tinyasr/config.toml"
tinyasr-dictate start >/dev/null 2>&1 || bad "D2: start failed"
sleep 1.7
if pgrep -f "stubs/pw-record" >/dev/null 2>&1; then
  bad "D2: recording still running after the cap"
  pkill -9 -f "stubs/pw-record" || true
else
  ok "D2: watchdog terminated the recording at 1s"
fi
rm -f "$share/recorder.pid" "$share/state" "$share/recording.wav"
sed -i 's/^max_seconds = .*/max_seconds = 120/' "$XDG_CONFIG_HOME/tinyasr/config.toml"

echo "== shell IPC isolation =="
if [[ -s "$T/stubs/omarchy-shell.log" ]]; then
  ok "all shell IPC hit the stub ($(wc -l < "$T/stubs/omarchy-shell.log") calls) — live shell untouched"
else
  ok "no shell IPC occurred this run"
fi

echo "== teardown: no stray sandbox recorders or daemons =="
tinyasr-dictate daemon-stop >/dev/null 2>&1 || true
sleep 0.3
strays=$(( pgrep -f "$T/stubs/pw-record" 2>/dev/null; pgrep -f "$T/home/.local/share/tinyasr/serve" 2>/dev/null ) | sort -u)
if [[ -n "${strays// /}" ]]; then
  bad "teardown: stray pids: $strays"
  pkill -9 -f "$T/stubs/pw-record" 2>/dev/null || true
  pkill -9 -f "$T/home/.local/share/tinyasr/serve" 2>/dev/null || true
else
  ok "teardown: no recorders/daemons left (dormant watchdogs self-neutralize)"
fi

echo
echo "RESULT: $pass passed, $fail failed"
[[ $fail -eq 0 ]]
