#!/usr/bin/env bash
# verify-stack.sh — one-command stack audit: the LIVE workstation vs the pinned versions.
#
# Why: the repo's core discipline is that pins are authority — but verifying them was a
# manual ritual (argv dumps, git describe, health probes) performed by hand at every bump.
# This turns the ritual into a battery: every component checked against its pin, PASS/FAIL/
# WARN/SKIP per component, exit 0 only when nothing FAILs. WARN/SKIP never fail the run
# (the Resolve app is not always running; the vision add-on is opt-in; network checks
# degrade). --fresh adds a "latest available" column (the wheel-watch culture, as a REPORT —
# bumps stay deliberate and verified, never automated).
#
# PINS: the PIN_* constants below are the pin record — update them at bump time, together
# with the STACK-LOG entry and the README "Verified stack" block (they drift together).
#
# Usage:
#   tools/verify-stack.sh            # human-readable audit
#   tools/verify-stack.sh --json     # machine-readable (JSON array on stdout)
#   tools/verify-stack.sh --fresh    # + latest-available report (network; degrades to SKIP)
set -uo pipefail

# ── PIN RECORD ───────────────────────────────────────────────────────────────
PIN_SPLASH="1.9.0"
PIN_OPENCODE="2.6.6"
PIN_OPENCODE_DESKTOP="2.6.6"  # companion cask, tracks the CLI pin (user rule 2026-12-16: bump both together; 2.6.0 = first native Rune desktop; 2.6.1 = vendor-feed self-update 2026-12-17, brew record synced same day via the API-index watcher; 2026-12-17 CLI→2.6.3 same day; app self-updated to 2.6.3 on the post-bump restart; cask tap flipped to 2.6.3 later same day (watcher aut_286b1cc30001Ayul6mdMo1T4YR fired and auto-stopped); 2026-12-18 CLI→2.6.4 + cask→2.6.4 same morning via the documented bump — release 03:30 PST, brew update FIRST showed the cask already flipped, app not running → clean cask upgrade, codesign VALID + spctl notarized, brew record reconciled at 2.6.4; 2026-12-19 CLI→2.6.5 + cask→2.6.5 SAME EVENING — the cask flip needed a watcher (homebrew-cask lagged the release ~1 h) AND a second lag layer was discovered: brew API-mode cask RESOLUTION uses the internal aggregate bundle (api/internal/packages.arm64_golden_gate.jws.json — a generation BEHIND the per-cask endpoint), so `brew upgrade --greedy` refused twice ("no newer app version was detected") while the per-cask endpoint already said 2.6.5; remedy = delete the stale internal-bundle cache files (regenerable) to force a re-fetch of the newer generation → clean upgrade 2.6.4→2.6.5, app not running, codesign VALID + spctl notarized (Anomaly Innovations 5NZ4Q7NXJ4), record==app==cask==2.6.5; watcher aut_2906d2c5e001OxgiUe8cRZv7Cg fired 15:30 + auto-stopped; 2026-12-20 post-power-outage sweep: both already live at 2.6.6 (CLI binary + desktop app self-updated; published 2026-12-20T07:28Z, Desktop/Web perf + sidebar only, no breaking/migrations/plugin-contract changes) — pin record only, no manual upgrade; codesign VALID + spctl notarized, record==app==cask==2.6.6)
PIN_MCP="v11.6.0"           # git describe in the install dir is the authority
PIN_RESOLVE_APP="21.2.2"
PIN_PRISMOR="1.91.5"
PIN_BLENDER_MCP="2.6.7"       # uvx pin in the LIVE ~/.config/opencode/opencode.json
PIN_BLENDER_PROTOCOL="22"     # ADDON_PROTOCOL_VERSION in the addon file
PIN_CV2="5.1.0.95"
PIN_MEDIAPIPE="1.5.0"
# ──────────────────────────────────────────────────────────────────────────────

SPLASH_PORT="${SPLASH_PORT:-8000}"
MCP_DIR="$HOME/Library/Application Support/davinci-resolve-mcp"
RESOLVE_APP="/Applications/DaVinci Resolve/DaVinci Resolve.app"
PRISMOR_BIN="$HOME/prismor-venv/bin/prismor"
PRISMOR_PLUGIN="$HOME/.config/opencode/plugins/prismor.js"
OC_CONFIG="$HOME/.config/opencode/opencode.json"
HEALTH_PROBE="$HOME/benchmarks/tools/plugin-health-probe.py"
VISION_PY="$HOME/resolve-vision-venv312/bin/python"
BLENDER_ADDON_GLOBS=(
  "$HOME/Library/Application Support/Blender/5.3/scripts/addons/blender_mcp.py"
  "$HOME/Library/Application Support/Blender/5.2/scripts/addons/blender_mcp.py"
)

JSON_MODE=0; FRESH=0
for arg in "$@"; do
  case "$arg" in
    --json) JSON_MODE=1 ;;
    --fresh) FRESH=1 ;;
    -h|--help) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done

RESULTS_FILE=$(mktemp); trap 'rm -f "$RESULTS_FILE"' EXIT
NPASS=0; NFAIL=0; NWARN=0; NSKIP=0

record() { # status component detail
  local status="$1" comp="$2" detail="$3"
  case "$status" in
    PASS) NPASS=$((NPASS + 1)) ;;
    FAIL) NFAIL=$((NFAIL + 1)) ;;
    WARN) NWARN=$((NWARN + 1)) ;;
    SKIP) NSKIP=$((NSKIP + 1)) ;;
  esac
  printf '%s|%s|%s\n' "$status" "$comp" "$detail" >> "$RESULTS_FILE"
  (( JSON_MODE == 0 )) && printf '[%s] %-22s %s\n' "$status" "$comp" "$detail"
  return 0
}

ver_of() { grep -oE '[0-9]+(\.[0-9]+){2,3}' <<<"$1" | head -1; }

# ── 1. splash engine ─────────────────────────────────────────────────────────
if command -v splash >/dev/null 2>&1; then
  v=$(splash --version 2>/dev/null | tail -1 | awk '{print $NF}')
  if [[ "$v" == "$PIN_SPLASH" ]]; then
    record PASS "splash" "$v (pin $PIN_SPLASH)"
  else
    record FAIL "splash" "live '$v', pin $PIN_SPLASH — deliberate bump or drift?"
  fi
else
  record FAIL "splash" "not in PATH"
fi

# live engine: /status + advertised model + pinned argv (the 12-flag battery)
if curl -sf --max-time 5 "http://127.0.0.1:${SPLASH_PORT}/status" >/dev/null 2>&1; then
  st=$(curl -sf --max-time 5 "http://127.0.0.1:${SPLASH_PORT}/status" 2>/dev/null | python3 -c "
import json, sys
d = json.load(sys.stdin)
print(d.get('ready'), d.get('memory_pressure', '?'))" 2>/dev/null)
  record PASS "splash /status" "ready+pressure: $st"
  model=$(curl -sf --max-time 5 "http://127.0.0.1:${SPLASH_PORT}/v1/models" 2>/dev/null | python3 -c "
import json, sys
d = json.load(sys.stdin)
print((d.get('data') or [{}])[0].get('id', '?'))" 2>/dev/null)
  case "$model" in
    meta-models/Muse-Glimmer-1.5-30B-GGUF:INT4-Q4_K)
      record PASS "splash model" "$model (the pinned daily-model slug since 2026-12-20)" ;;
    unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_XL)
      record PASS "splash model" "$model (the pinned BACKUP slug — a --Qwen4 run)" ;;
    *) record WARN "splash model" "'$model' — outside the pinned model set" ;;
  esac
  pids=$(pgrep -f "splash serve|server[.]server" 2>/dev/null || true)
  if [[ -n "$pids" ]]; then
    procs=$(printf '%s\n' "$pids" | xargs ps -o command= -p 2>/dev/null)
  else
    procs=""
  fi
  if [[ -n "$procs" ]]; then
    n_ok=0; n_tot=0; miss=""
    check_flag() { # regex label
      n_tot=$((n_tot + 1))
      if grep -qE -- "$1" <<<"$procs"; then n_ok=$((n_ok + 1)); else miss="$miss $2"; fi
    }
    nsamp=$(grep -o -- "--sampling-default" <<<"$procs" | wc -l | tr -d ' ')
    n_tot=$((n_tot + 1))
    if (( nsamp >= 3 )); then n_ok=$((n_ok + 1)); else miss="$miss --sampling-default(x3: $nsamp)"; fi
    # top_k is model-matched (Muse 64, Qwen4 20) — the 2026-12-20 carryover
    # bug shipped a count-correct but value-wrong argv; check the value.
    topk=$(grep -oE -- "--sampling-default[= ]top_k=[0-9]+" <<<"$procs" | head -1 | grep -oE "[0-9]+$" || true)
    case "$model" in
      meta-models/Muse-Glimmer-1.5-30B-GGUF:INT4-Q4_K) want_topk=64 ;;
      unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_XL) want_topk=20 ;;
      *) want_topk="" ;;
    esac
    if [[ -n "$want_topk" ]]; then
      n_tot=$((n_tot + 1))
      if [[ "$topk" == "$want_topk" ]]; then n_ok=$((n_ok + 1)); else miss="$miss top_k=$topk(want $want_topk for $model)"; fi
    fi
    check_flag -- "--default-reasoning-effort[= ]high" effort
    check_flag -- "--thinking-token-budget[= ]32768" budget
    check_flag -- "--queue-size[= ]64" queue-size
    check_flag -- "--shutdown-timeout[= ]15" shutdown-timeout
    check_flag -- "--weights[= ]auto" weights
    check_flag -- "--persistent-cache" persistent-cache
    check_flag -- "--max-memory" max-memory
    check_flag -- "--max-cache-disk" max-cache-disk
    check_flag -- "--cache-dir" cache-dir
    if [[ -z "$miss" ]]; then
      record PASS "splash argv" "$n_ok/$n_tot pinned flags present on the live process"
    else
      record FAIL "splash argv" "$n_ok/$n_tot — missing:$miss"
    fi
  else
    record WARN "splash argv" "no live 'splash serve' process found (engine up but argv unaudited?)"
  fi
else
  record WARN "splash live" "engine not answering on :${SPLASH_PORT} (status/argv skipped)"
fi

# ── 2. opencode ──────────────────────────────────────────────────────────────
if command -v opencode >/dev/null 2>&1; then
  v=$(ver_of "$(opencode --version 2>/dev/null | tail -1)")
  if [[ "$v" == "$PIN_OPENCODE" ]]; then
    record PASS "opencode" "$v (pin $PIN_OPENCODE)"
  else
    record FAIL "opencode" "live '$v', pin $PIN_OPENCODE"
  fi
else
  record FAIL "opencode" "not in PATH"
fi

# ── 2b. opencode desktop — companion cask, tracks the CLI pin ───────────────
if command -v brew >/dev/null 2>&1 && brew list --cask opencode-desktop >/dev/null 2>&1; then
  dv=$(ver_of "$(brew list --cask opencode-desktop --versions 2>/dev/null)")
  if [[ "$dv" == "$PIN_OPENCODE_DESKTOP" ]]; then
    record PASS "opencode-desktop" "$dv (pin $PIN_OPENCODE_DESKTOP, tracks CLI)"
  else
    record FAIL "opencode-desktop" "cask '$dv', pin $PIN_OPENCODE_DESKTOP (keep in sync with CLI bump)"
  fi
else
  record WARN "opencode-desktop" "cask not installed"
fi

# ── 3. community MCP (+ advanced leg) ────────────────────────────────────────
if [[ -d "$MCP_DIR/.git" ]]; then
  v=$(git -C "$MCP_DIR" describe --tags 2>/dev/null)
  if [[ "$v" == "$PIN_MCP" ]]; then
    record PASS "davinci-resolve-mcp" "$v (pin $PIN_MCP)"
  else
    record FAIL "davinci-resolve-mcp" "describe '$v', pin $PIN_MCP"
  fi
  if [[ -f "$MCP_DIR/.davinci-resolve-mcp-managed.json" ]]; then
    record PASS "mcp managed marker" "present"
  else
    record WARN "mcp managed marker" "absent — auto-updater may have replaced the tree"
  fi
  if [[ -f "$MCP_DIR/bin/davinci-resolve-advanced-mcp.mjs" && -d "$MCP_DIR/resolve-advanced" ]]; then
    record PASS "resolve-advanced" "bin/*.mjs + resolve-advanced/ present (same clone, same tag)"
  else
    record FAIL "resolve-advanced" "bin/*.mjs or resolve-advanced/ missing from the clone"
  fi
else
  record FAIL "davinci-resolve-mcp" "install dir not a git clone: $MCP_DIR"
fi

# ── 4. Resolve app (+ built-in MCP surface note) ─────────────────────────────
if [[ -d "$RESOLVE_APP" ]]; then
  v=$(defaults read "$RESOLVE_APP/Contents/Info" CFBundleShortVersionString 2>/dev/null)
  if [[ "$v" == "$PIN_RESOLVE_APP" ]]; then
    record PASS "resolve app" "$v (pin $PIN_RESOLVE_APP)"
  else
    record FAIL "resolve app" "live '$v', pin $PIN_RESOLVE_APP"
  fi
  if pgrep -f "DaVinci Resolve.app/Contents/MacOS" >/dev/null 2>&1; then
    record PASS "resolve running" "app is up — built-in MCP (19 tools) reachable via the servers"
  else
    record SKIP "resolve running" "app not running (built-in surface unaudited — 74-tool census needs it up)"
  fi
else
  record SKIP "resolve app" "not at $RESOLVE_APP"
fi

# ── 5. Prismor security layer ────────────────────────────────────────────────
if [[ -x "$PRISMOR_BIN" ]]; then
  v=$("$PRISMOR_BIN" --version 2>/dev/null | tail -1 | awk '{print $NF}')
  if [[ "$v" == "$PIN_PRISMOR" ]]; then
    record PASS "prismor" "$v (pin $PIN_PRISMOR)"
  else
    record FAIL "prismor" "live '$v', pin $PIN_PRISMOR"
  fi
else
  record FAIL "prismor" "CLI not at $PRISMOR_BIN"
fi
if [[ -f "$PRISMOR_PLUGIN" ]]; then
  n=$(grep -cE "^export default" "$PRISMOR_PLUGIN" 2>/dev/null || echo 0)
  if (( n == 1 )); then
    record PASS "prismor plugin" "stock V2 emission (single export default)"
  else
    record FAIL "prismor plugin" "$n export-default lines — not the stock V2 shape (re-run install-hooks)"
  fi
else
  record WARN "prismor plugin" "no plugin file at $PRISMOR_PLUGIN (hooks not installed?)"
fi
if [[ -f "$HEALTH_PROBE" ]]; then
  probe_out=$(python3 "$HEALTH_PROBE" 2>&1 | tail -3)
  if grep -q "HEALTHY" <<<"$probe_out"; then
    record PASS "prismor health probe" "$(grep -oE 'HEALTHY[^)]*' <<<"$probe_out" | head -1)"
  else
    record WARN "prismor health probe" "not HEALTHY: $(tail -1 <<<"$probe_out")"
  fi
else
  record SKIP "prismor health probe" "$HEALTH_PROBE not found"
fi

# ── 6. Blender MCP leg ───────────────────────────────────────────────────────
addon_found=0
for f in "${BLENDER_ADDON_GLOBS[@]}"; do
  if [[ -f "$f" ]]; then
    addon_found=1
    v=$(grep -m1 "^ADDON_PROTOCOL_VERSION = " "$f" | awk '{print $NF}')
    if [[ "$v" == "$PIN_BLENDER_PROTOCOL" ]]; then
      record PASS "blender addon" "protocol $v (pin $PIN_BLENDER_PROTOCOL) — ${f##*/Blender/}"
    else
      record FAIL "blender addon" "protocol '$v', pin $PIN_BLENDER_PROTOCOL — ${f##*/Blender/}"
    fi
  fi
done
(( addon_found == 1 )) || record SKIP "blender addon" "no addon file found (Blender not provisioned?)"
if [[ -f "$OC_CONFIG" ]]; then
  pin=$(python3 -c "
import json
d = json.load(open('$OC_CONFIG'))
cmd = d.get('mcp', {}).get('servers', {}).get('blender', {}).get('command', [])
print(' '.join(cmd))" 2>/dev/null)
  if grep -qF "mcp-for-blender@$PIN_BLENDER_MCP" <<<"$pin"; then
    record PASS "blender uvx pin" "$pin (pin $PIN_BLENDER_MCP)"
  else
    record FAIL "blender uvx pin" "live config says '$pin', pin $PIN_BLENDER_MCP"
  fi
else
  record SKIP "blender uvx pin" "$OC_CONFIG not found"
fi

# ── 7. vision add-on (opt-in) ────────────────────────────────────────────────
if [[ -x "$VISION_PY" ]]; then
  # package versions (importlib.metadata), not module versions: the pins are the pip
  # artifacts (opencv 5.1.0.95's cv2.__version__ reports only "5.1.0") — same reference
  # the wheel-watch uses
  vers=$("$VISION_PY" -c "
from importlib.metadata import version
import mediapipe
print(version('opencv-contrib-python'), mediapipe.__version__)" 2>/dev/null)
  read -r cv2v mpv <<<"$vers"
  if [[ "$cv2v" == "$PIN_CV2" && "$mpv" == "$PIN_MEDIAPIPE" ]]; then
    record PASS "vision venv" "opencv $cv2v + mediapipe $mpv (pins $PIN_CV2/$PIN_MEDIAPIPE)"
  else
    record FAIL "vision venv" "live 'opencv $cv2v mediapipe $mpv', pins $PIN_CV2/$PIN_MEDIAPIPE"
  fi
else
  record SKIP "vision venv" "not at $VISION_PY (opt-in add-on)"
fi

# ── 8. --fresh: latest-available report (network; degrades, never fails) ─────
if (( FRESH == 1 )); then
  latest() { # label command — prints "latest X" or SKIPs on any failure
    local out
    if out=$(eval "$2" 2>/dev/null) && [[ -n "$out" ]]; then
      record PASS "latest: $1" "$out (pin: ${3:-?})"
    else
      record SKIP "latest: $1" "unavailable (network or tooling)"
    fi
  }
  latest "splash" "brew info --json incoai/tap/splash 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin)[0][\"versions\"][\"stable\"])'" "$PIN_SPLASH"
  latest "davinci-resolve-mcp" "npm view davinci-resolve-mcp version" "$PIN_MCP"
  latest "mcp-for-blender" "$HOME/prismor-venv/bin/pip index versions mcp-for-blender 2>/dev/null | grep -oE '[0-9]+(\.[0-9]+){2,3}' | head -1" "$PIN_BLENDER_MCP"
  latest "opencode" "npm view @opencode/cli version" "$PIN_OPENCODE"
  latest "opencode-desktop" "brew info --cask opencode-desktop 2>/dev/null | head -1 | grep -oE '[0-9]+(\.[0-9]+){2,3}' | head -1" "$PIN_OPENCODE_DESKTOP"
  latest "prismor" "$HOME/prismor-venv/bin/pip index versions prismor 2>/dev/null | grep -oE '[0-9]+(\.[0-9]+){2,3}' | head -1" "$PIN_PRISMOR"
  if [[ -x "$VISION_PY" ]]; then
    latest "mediapipe" "$VISION_PY -m pip index versions mediapipe 2>/dev/null | grep -oE '[0-9]+(\.[0-9]+){2,3}' | head -1" "$PIN_MEDIAPIPE"
    latest "opencv-contrib" "$VISION_PY -m pip index versions opencv-contrib-python 2>/dev/null | grep -oE '[0-9]+(\.[0-9]+){2,3}' | head -1" "$PIN_CV2"
  fi
fi

# ── summary ──────────────────────────────────────────────────────────────────
if (( JSON_MODE == 1 )); then
  python3 - "$RESULTS_FILE" <<'PY'
import json, sys
rows = [l.rstrip("\n").split("|", 2) for l in open(sys.argv[1]) if l.strip()]
print(json.dumps([{"status": s, "component": c, "detail": d} for s, c, d in rows], indent=1))
PY
else
  echo
  echo "summary: $NPASS PASS, $NFAIL FAIL, $NWARN WARN, $NSKIP SKIP"
  (( NFAIL == 0 )) || echo "→ FAILURES present: fix or bump the pin record (STACK-LOG entry required)"
fi
(( NFAIL == 0 )) || exit 1
exit 0
