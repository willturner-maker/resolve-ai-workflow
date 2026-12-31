#!/bin/bash
# start.sh — starts the Splash engine, dashboard, metrics, Prismor dashboard, and OpenCode.
# ~/bin/start.sh is a SYMLINK to this file (since 2026-12-05, after it drifted from
# the live copy twice: 2026-11-29 and 2026-12-05 — the live copy kept an old model
# default while this one moved on). Edit HERE; there is nothing to install.
# If ~/bin/start.sh ever becomes a regular file again, re-link:
#   ln -sf ~/resolve-ai-workflow/start.sh ~/bin/start.sh
#
# DaVinci Resolve is not launched here — the MCP server starts it headless on
# first use (launching the GUI here only races that).
#
# Tune via env vars rather than editing (sized for a 96 GB M5 Ultra with
# Resolve co-resident; smaller machines try MAX_MEMORY=24G–32G):
#   MAX_MEMORY=56G        leaves ~40 GB slack; 48G capped the KV pool below the
#                         262k context, 64G starved a Resolve UHD render.
#   MAX_CACHE_DISK=256G   64G and 128G both hit quota and evicted warm prefixes.
#                         Binds only at NEXT launch; never restart mid-session.
#   REASONING_EFFORT=high     default when requests set none. Nano supports
#                         low/high/max; Muse Glimmer also accepts medium/xhigh.
#   SAMPLING_DEFAULTS=""      empty = engine family defaults (Nano and other
#                         SERVE_MODEL values); Muse Glimmer uses top_k=64.
#                         Greedy A/B arm: SAMPLING_DEFAULTS="temperature=0.0".
#   THINKING_BUDGET=32768    cap on thinking per thinking request that sets none.
#                         Never bound at medium (largest step 2,348); xhigh consumed
#                         the previous 16384 in full. Binds only at NEXT launch.
#   QUEUE_SIZE=64         requests admitted at once, running or waiting; the rest get
#                         503. Splash default is 32 (measured ceiling 2026-11-19).
#                         Raise to 96 for a concurrent-load bench day.
#   DASH_PIN=<sha>        splash-dashboard commit pin (upstream's first tags
#                         landed 2026-12-16; the pin stays a SHA per procedure);
#                         empty string = track what's on disk.
# One-off example: MAX_MEMORY=32G MAX_CACHE_DISK=64G ./start.sh

set -euo pipefail

# Homebrew must be on PATH even from shells that never sourced the login profile,
# or the metrics leg mis-detects formulae and hides brew's errors.
PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

# ── Configuration ──────────────────────────────────────────────────
# Daily default (TRIAL from 2026-12-30): Mistral 5 Nano UD-Q4_K_XL
# (agbench-49a 21/21, SWE-bench Pro 92/92; tau² weaker than Muse — see
# RECORD-agbench-49a). Muse Glimmer 1.5 30B INT4-Q4_K is the backup via
# --muse. Prior default was Muse (2026-12-29 reversal, then this trial).
# Nano arm: unsloth Q4 (native MXFP4 experts) — swapped from the ISTA-DASLab
# IQ3_XXS arm 2026-12-29 (IQ3_XXS compressed experts to ~3 bits).
MODEL_MUSE="meta-models/Muse-Glimmer-1.5-30B-GGUF:INT4-Q4_K"                 # backup (--muse)
MODEL_NANO="unsloth/NemoChonk-Nano-95B-A7B-Preview-GGUF:UD-Q4_K_XL"          # daily default

SPLASH_PORT=8000
DASH_PORT=8280

MAX_CACHE_DISK="${MAX_CACHE_DISK:-256G}"
PERSISTENT_CACHE=1
_MAX_MEMORY_EXPLICIT="${MAX_MEMORY+x}"
MAX_MEMORY="${MAX_MEMORY:-56G}"
# Nano needs 64G for the full 1M context (49a measured at 64G: bound=model);
# Glimmer's 56G default stands. Applied only when MAX_MEMORY was not set.
# Muse Glimmer defaults to high; supported efforts are low/medium/high/xhigh.
# Nano supports low/high/max. Per-request reasoning_effort overrides per call.
REASONING_EFFORT="${REASONING_EFFORT:-high}"
# Sampling defaults are resolved after flag parsing: Muse Glimmer uses its
# published top_k=64 point; Nano uses the recommended temperature=1.0 /
# top_p=1.0 / min_p=0.005 set; other SERVE_MODEL values leave the engine
# family defaults in place. An explicit SAMPLING_DEFAULTS env wins.
SAMPLING_DEFAULTS="${SAMPLING_DEFAULTS:-}"
# Budget-abiding: the engine charges for thinking it generates, not for the ceiling,
# so a larger cap is free while unused and only bounds a runaway step. 32768 is ~14x
# the largest single step seen at medium (2,348) and ~2x the xhigh worst case.
_THINKING_BUDGET_EXPLICIT="${THINKING_BUDGET+x}"
THINKING_BUDGET="${THINKING_BUDGET:-32768}"   # caps runaway thinking; 16384->32768 on 2026-11-19: medium peaks ~2.4k/step (never bound), but xhigh once consumed all 16k (16,385 tok) and long written instructions need the headroom
# Nano uses the same 32768 thinking ceiling as the default/Muse arm.
# Request caps remain a separate setting and must be matched for A/B comparisons.
# Applied only when THINKING_BUDGET unset.
# Requests admitted at once, running or waiting; anything past this gets HTTP 503
# (frontend_overloaded). Splash default is 32, and the 2026-11-19 KV run proved that is
# the binding ceiling for concurrent-load work: w32 admitted, w33 refused instantly with
# waiting_concurrency=0 (refused, never queued). 64 gives the KV stage room to show real
# queueing/spill behaviour and leaves slack over one interactive session. Bench day only:
# QUEUE_SIZE=96 ./start.sh if you want to probe past 64 concurrent streams.
QUEUE_SIZE="${QUEUE_SIZE:-64}"

# Persistent cache location — moved OFF the home disk (2026-12-07): the 256G tier was
# saturating ~/Library/Caches/Splash on the boot volume (quota-bound). The external NVMe
# volume is performance-equivalent for this workload (measured 2.60 GB/s fsync write vs
# 6.47 internal; the tier consumes ~2.3 MB/restore at ~18 MB/s effective — engine-overhead
# bound with ~145x headroom, so the interface never binds). Default auto-detects the
# instrument-tree volume via the unique /Volumes/*/local.AI/bench marker (named-volume
# rule keeps the real volume out of the repo); override with EXTERNAL_CACHE=<path>.
# Takes effect at the NEXT engine restart; the old home tier becomes orphaned then —
# verify (gate + restore percentiles) before reclaiming. NOTE: the engine now requires
# this volume mounted at startup (the existing validation below fails closed otherwise).
if [ -z "${EXTERNAL_CACHE:-}" ]; then
  # || true: the detection is fail-open BY DESIGN (absent/ambiguous -> home default), but
  # under `set -e` a failing ls in the substitution kills the script SILENTLY (stderr is
  # suppressed) — on Linux (no /Volumes at all) that was a silent exit 2, caught by the CI
  # dry-run step on 2026-12-08. The match found via the glob is still applied below.
  _cv=$(ls -d /Volumes/*/local.AI/bench 2>/dev/null || true)
  _cn=$(printf '%s\n' "$_cv" | grep -c . || true)
  if [ "$_cn" = "1" ]; then
    EXTERNAL_CACHE="${_cv%/local.AI/bench}/local.AI/splash-cache"
  fi
fi
EXTERNAL_CACHE="${EXTERNAL_CACHE:-}"   # fail-open: absent/ambiguous -> home-disk default

OPEN_MACMON=1               # second Terminal window running the macmon TUI
OPEN_METRICS=1              # Prometheus (:9090) + Grafana (:3000); --no-metrics skips
OPEN_PRISMOR_DASH=1         # Prismor web dashboard (:7070, loopback); --no-prismor skips
                            # (--headless also skips macmon; dashboard guarded below)

LOG_DIR="${HOME}/Library/Logs/splash"
LOG_OUT="${LOG_DIR}/splash.out.log"
LOG_ERR="${LOG_DIR}/splash.err.log"
mkdir -p "$LOG_DIR"
[[ -L "$LOG_OUT" ]] && rm -f "$LOG_OUT"

DASH_DIR="${HOME}/splash-dashboard"
# Known-good commit of splash-dashboard. Upstream published its FIRST release tags
# 2026-12-16 (v0.5.0 = a32c774, v0.5.1 = dc4c4dd — the 2026-11-27 "no tags" note
# is retired), but the pin stays a SHA per procedure. Since 2026-12-15 the pin is an UPSTREAM
# SHA — the local title-fix patch is retired (upstream merged d35d5cf, the fix
# for issue #3 filed from it): the tab title follows the served model and the
# static fallback is "Splash Engine — Dashboard".
# PIN HISTORY: 2d6f062 (on upstream b5b82c43) → f15b14d (on upstream d5571ce,
# 2026-12-15 sync — upstream merged d35d5cf (2026-12-16T00:06Z): the maintainer's fix for issue #3
# (filed from our local patch; the tab title now follows the served model and
# the static title/header placeholders are neutral). The LOCAL fix is RETIRED:
# pin bumped f15b14d → d35d5cf, tools/splash-dashboard-title-fix.patch deleted
# (the section-2 guard self-neutrals on content that already carries the fix and
# skips cleanly with no patch file), local-patch branch dropped from the clone.
# This sync also carries 9325d26 (post-merge docs + D4/D5 one-liners — dash.py
# 401/403 auth errors now distinguish "no key sent" from "rejected key"), so
# dash.py CHANGED and the dashboard process was restarted on the new tree.
# 2026-12-16 sync — pin d35d5cf → 5632bc8 (upstream HEAD; fast-forward, 23 commits:
# upstream's FIRST release tags appeared — v0.5.0 = a32c774, v0.5.1 = dc4c4dd
# "Release-gated self-update: check + install on release tags, not main" — plus
# ledger/docs + research reports; HEAD is doc-only above v0.5.1). dash.py flag
# surface re-verified unchanged (--host/--port/--engine-port/--no-update-check all
# still accepted; --no-update-check keeps the NEW UpdateChecker disabled); title
# fix present (static/app.js:322). Dashboard restarted on the new tree (:8280 → 200).
#
# 2026-12-15 sync — upstream merged PR #1 DanGTG/dashboard-polish + post-merge
# F1-F4 fixes incl. an innerHTML-escaping security fix; the old base b5b82c43
# lineage is NOT an ancestor of the new main — the divergence note above is
# moot, the clone re-based cleanly). The new base DROPPED the --no-engine-key
# flag (the engine key is now proxied by dash.py from $SPLASH_API_KEY — unset =
# keyless, our case) and ADDED an update checker (read-only git fetch /6h + an
# optional in-place-install button gated on the checker's verdict) — the launch
# args below drop --no-engine-key and pass --no-update-check so the UI can never
# one-click move the pinned clone off its patch; updates go through the SYNC
# PROCEDURE. Set DASH_PIN="" to track whatever is on disk.
#
# FIX PROTECTION: the delta is exported at
#   $HOME/resolve-ai-workflow/tools/splash-dashboard-title-fix.patch
# (committed in the launcher repo) and re-applied by section 2 below whenever the
# checked-out content lacks it — a pin bump, a rebase, or a fresh re-clone can never
# silently drop it (regenerated from f15b14d 2026-12-15; applies cleanly to d5571ce).
# RETIRED 2026-12-15: the fix is upstream (d35d5cf) — the patch file was deleted and
# the section-2 guard self-neutrals on content that already carries the fix. If a
# future local delta is ever needed, regenerate at that path + follow the procedure.
# SYNC PROCEDURE: fetch upstream → rebase/cherry-pick local-patch onto the new base
# → regenerate the exported patch as a RAW DIFF (git diff <old-base> <patch-commit> >
# the path above — NOT git format-patch: its From: line embeds the author email and
# precommit-scan refuses it; git apply needs no mail wrapper) → bump DASH_PIN here.
# If any step is skipped, the section-2 apply still restores the fix; if upstream
# ever changes those lines it warns instead (drift).
DASH_PIN="${DASH_PIN:-5632bc8a24dc1d90c1dfb11623d0782bf737b57a}"
DASH_PID_FILE="${HOME}/.splash-dashboard.pid"
SPLASH_PID_FILE="${HOME}/.splash.pid"

# Prismor dashboard: served by the pinned user-scope install's CLI (self-hosted,
# loopback-only). Prismor itself needs no daemon — its hooks ride OpenCode's
# plugin — so "prismor running" == hooks installed; this leg only adds the viewer.
PRISMOR_BIN="${PRISMOR_BIN:-$HOME/prismor-venv/bin/prismor}"
PRISMOR_DASH_PORT="${PRISMOR_DASH_PORT:-7070}"
PRISMOR_DASH_PID_FILE="${HOME}/.prismor-dashboard.pid"

# Which opencode.json applies at handoff comes from the cwd — the dashboard leg
# below cds away, so the OpenCode step cds back here explicitly.
# Override: RESOLVE_AI_PROJECT=~/benchmarks start.sh
PROJECT_DIR="${RESOLVE_AI_PROJECT:-$HOME/resolve-ai-workflow}"

# ── Parse flags ────────────────────────────────────────────────────
# SERVE_MODEL env override (cross-model bench arms, e.g.
# SERVE_MODEL=unsloth/Inkling-2-Mini-GGUF:UD-Q4_K_M start.sh --headless).
# Unset = daily default (Mistral 5 Nano UD-Q4_K_XL, trial); published rows stay reproducible.
# The --nano flag (below) overrides both for the backup model on a given run.
MODEL="${SERVE_MODEL:-$MODEL_NANO}"
DRY_RUN=0
for arg in "$@"; do
  case "$arg" in
    --dry-run|--print-only) DRY_RUN=1 ;;
    --no-macmon) OPEN_MACMON=0 ;;
    --no-metrics) OPEN_METRICS=0 ;;
    --no-prismor) OPEN_PRISMOR_DASH=0 ;;
    --headless)
      # For scripted chains/model swaps: engine + metrics only. Without this the
      # final `exec opencode` (and the attached dashboard TUI) never returns when
      # stdin isn't a terminal, which wedges any script that called start.sh.
      HEADLESS=1; OPEN_MACMON=0 ;;
    --low|--medium|--high|--xhigh|--max) REASONING_EFFORT="${arg#--}" ;;
    --effort=*) REASONING_EFFORT="${arg#--effort=}" ;;
    # Backup model for this run; the flag overrides SERVE_MODEL/default.
    --nano) MODEL="$MODEL_NANO" ;;
    --muse) MODEL="$MODEL_MUSE" ;;
    -h|--help)
      echo "Usage: $0 [--nano|--muse] [--low|--medium|--high|--xhigh|--max] [--no-macmon] [--no-metrics] [--no-prismor] [--headless] [--dry-run]"
      echo "  Model: Mistral 5 Nano UD-Q4_K_XL (daily default, trial);"
      echo "         --muse = Muse Glimmer 1.5 30B INT4-Q4_K; --nano = Nano; SERVE_MODEL=<slug> = any model"
      echo "  The engine serves ONE model; set opencode's model to the slug start.sh prints"
      echo "  Thinking depth: Muse --low | --medium | --high | --xhigh; Nano --low | --high | --max, or REASONING_EFFORT=<value>"
      echo "  --dry-run: print the fully assembled engine command + every leg's plan, start nothing"
      echo "  Env overrides: MAX_MEMORY=56G MAX_CACHE_DISK=256G QUEUE_SIZE=64 SAMPLING_DEFAULTS=\"temperature=1.0 top_p=0.95 top_k=64\" EXTERNAL_CACHE=/path RESOLVE_AI_PROJECT=~/resolve-ai-workflow PRISMOR_BIN=<path> PRISMOR_DASH_PORT=7070"
      exit 0 ;;
    *) echo "Unknown argument: $arg (try --help)" >&2; exit 1 ;;
  esac
done

# Model-matched sampling defaults (see the SAMPLING_DEFAULTS block above):
# Muse Glimmer uses its published top_k=64 point; Nano and other SERVE_MODEL
# values leave SAMPLING_DEFAULTS empty so the engine family defaults apply.
# An explicit SAMPLING_DEFAULTS env is always kept as-is.
if [[ -z "$SAMPLING_DEFAULTS" ]]; then
  case "$MODEL" in
    "$MODEL_MUSE")  SAMPLING_DEFAULTS="temperature=1.0 top_p=0.95 top_k=64" ;;
    "$MODEL_NANO")  SAMPLING_DEFAULTS="temperature=1.0 top_p=1.0 min_p=0.005" ;;
    *)              SAMPLING_DEFAULTS="" ;;
  esac
fi
if [[ "$MODEL" == "$MODEL_NANO" && -z "${_THINKING_BUDGET_EXPLICIT:-}" ]]; then
  THINKING_BUDGET=32768
fi
if [[ "$MODEL" == "$MODEL_NANO" && -z "${_MAX_MEMORY_EXPLICIT:-}" ]]; then
  MAX_MEMORY=64G
fi

info()  { echo "→ $*"; }
warn()  { echo "⚠ $*"; }
error() { echo "✗ $*" >&2; exit 1; }

if [[ "$MODEL" == "$MODEL_NANO" ]]; then
  case "$REASONING_EFFORT" in
    low|high|max) ;;
    *) error "invalid effort '$REASONING_EFFORT' for Nano — use low, high or max" ;;
  esac
elif [[ "$MODEL" == "$MODEL_MUSE" ]]; then
  case "$REASONING_EFFORT" in
    low|medium|high|xhigh) ;;
    *) error "invalid effort '$REASONING_EFFORT' for Muse Glimmer — use low, medium, high or xhigh" ;;
  esac
else
  case "$REASONING_EFFORT" in
    low|medium|high|xhigh|max) ;;
    *) error "invalid effort '$REASONING_EFFORT' — use low, medium, high, xhigh or max" ;;
  esac
fi

if ! [[ "$QUEUE_SIZE" =~ ^[0-9]+$ ]] || (( QUEUE_SIZE < 1 )); then
  error "invalid QUEUE_SIZE '$QUEUE_SIZE' — must be a positive integer (splash default 32)"
fi

kill_pidfile() {
  local pidfile="$1" label="${2:-process}"
  if [[ -f "$pidfile" ]]; then
    local old; old=$(cat "$pidfile" 2>/dev/null || true)
    if [[ -n "$old" ]] && kill -0 "$old" 2>/dev/null; then
      info "Stopping previous $label (pid $old)..."
      kill "$old" 2>/dev/null || true
      for _ in 1 2 3; do kill -0 "$old" 2>/dev/null || break; sleep 0.4; done
      if kill -0 "$old" 2>/dev/null; then warn "Force-killing $label"; kill -9 "$old" 2>/dev/null || true; fi
    fi
    rm -f "$pidfile"
  fi
}

tail_logs_on_failure() {
  echo "── last 40 lines of $LOG_OUT ──" >&2; tail -n 40 "$LOG_OUT" 2>/dev/null || true
  echo "── last 40 lines of $LOG_ERR ──" >&2; tail -n 40 "$LOG_ERR" 2>/dev/null || true
}

if (( DRY_RUN )); then
  # preview mode: missing binaries are warnings, never fatal — the assembled
  # command is the product (this is what CI exercises on a bare runner)
  command -v splash   >/dev/null 2>&1 || warn "[dry-run] splash not in PATH — fine for a preview"
  command -v opencode >/dev/null 2>&1 || warn "[dry-run] opencode not in PATH — fine for a preview"
  [[ -n "$EXTERNAL_CACHE" && ! -d "$EXTERNAL_CACHE" ]] && warn "[dry-run] EXTERNAL_CACHE path does not exist: $EXTERNAL_CACHE"
else
  command -v splash >/dev/null 2>&1 || error "splash not found in PATH (brew tap incoai/tap && brew install incoai/tap/splash)"
  command -v opencode >/dev/null 2>&1 || error "opencode not found in PATH (run install.sh first)"
  [[ -n "$EXTERNAL_CACHE" && ! -d "$EXTERNAL_CACHE" ]] && error "EXTERNAL_CACHE path does not exist: $EXTERNAL_CACHE"
fi

# ── 1. Start Splash ────────────────────────────────────────────────
info "Starting Splash server with model: $MODEL"
info "  max-memory=$MAX_MEMORY  max-cache-disk=$MAX_CACHE_DISK  persistent-cache=$PERSISTENT_CACHE"
info "  cache-dir=${EXTERNAL_CACHE:-<home default>}"
info "  default-reasoning-effort=$REASONING_EFFORT  thinking-token-budget=$THINKING_BUDGET  sampling-defaults=${SAMPLING_DEFAULTS:-<family defaults>}"
info "  queue-size=$QUEUE_SIZE (splash default 32; beyond this the frontend returns 503)"
info "  activations=auto (splash 1.9.3 default; INT8 prefill + model-dependent decode)"

SERVE_ARGS=(serve --model "$MODEL" --port "$SPLASH_PORT"
  --max-cache-disk "$MAX_CACHE_DISK"
  --max-memory "$MAX_MEMORY"
  --expert-memory auto          # elastic expert store (splash >= 1.6.0); a fixed size disables elasticity
  --default-reasoning-effort "$REASONING_EFFORT"
  --thinking-token-budget "$THINKING_BUDGET"
  --queue-size "$QUEUE_SIZE"
  --allowed-host host.docker.internal  # Harbor/Docker trials reach the loopback
                                       # engine via host.docker.internal (swebench-pro
                                       # Stage 0, 2026-12-21; does not change bind)
  --shutdown-timeout 15s        # splash >= 1.7.4: first SIGTERM drains running requests up to 15 s
                                # (stop.sh's TERM then finishes in-flight bench trials instead of
                                # killing them; second signal still stops at once)
  --weights auto               # splash >= 1.7.4: BF16-lossless load of F32 tensors (memory +
                                # decode wins). Byte-neutral on the 1.7.4 transition probe set
                                # (benchmarks: splash-1.7.4-transition epoch arm, 2026-11-28).
                                # Moves the cache namespace: persistent SSD cache refills once.
  --activations auto)          # splash 1.9.2+: default — INT8 prefill (Nano + Muse)
                                # and model-dependent INT8 decode.
                                #
                                # Pinned explicitly so a future default flip can't move the
                                # stack silently. --activations bf16 restores the 1.9.1 path.
[[ $PERSISTENT_CACHE -eq 1 ]] && SERVE_ARGS+=(--persistent-cache)
[[ -n "$EXTERNAL_CACHE" ]] && SERVE_ARGS+=(--cache-dir "$EXTERNAL_CACHE")
for _sd in $SAMPLING_DEFAULTS; do SERVE_ARGS+=(--sampling-default "$_sd"); done

if (( DRY_RUN )); then
  # Zero-side-effect preview: exits BEFORE any kill/launch/truncation below, so
  # a dry-run can never touch a running engine, a log file, or a window. The
  # assembled SERVE_ARGS line is the product (CI asserts the pinned flags on it).
  info "[dry-run] preview only — no process will be started, killed, or window opened"
  info "[dry-run] engine command: splash ${SERVE_ARGS[*]}"
  info "[dry-run] would kill+restart via pidfiles: splash, dashboard, prismor dashboard"
  if [[ ${HEADLESS:-0} -eq 1 ]]; then
    info "[dry-run] --headless: dashboard + opencode legs skipped (engine path only)"
    [[ $OPEN_METRICS -eq 1 ]] && info "[dry-run] would start metrics services (prometheus :9090, grafana :3000)"
  else
    _metrics="skipped"; [[ $OPEN_METRICS -eq 1 ]] && _metrics="prometheus :9090 + grafana :3000"
    _prismor="skipped"; [[ $OPEN_PRISMOR_DASH -eq 1 ]] && _prismor=":$PRISMOR_DASH_PORT"
    _macmon="skipped";  [[ $OPEN_MACMON -eq 1 ]] && _macmon="Terminal window"
    info "[dry-run] would start: dashboard :$DASH_PORT · metrics $_metrics · prismor dashboard $_prismor · macmon $_macmon"
    info "[dry-run] would exec: opencode (project $PROJECT_DIR)"
  fi
  exit 0
fi

kill_pidfile "$SPLASH_PID_FILE" "Splash"
pkill -f "splash serve" 2>/dev/null || true
# Kill the supervisor too: it respawns serve-native children with the OLD args.
pkill -f -- "-m server[.]server" 2>/dev/null || true
sleep 1
lsof -iTCP:"$SPLASH_PORT" -sTCP:LISTEN >/dev/null 2>&1 && warn "Port $SPLASH_PORT still in use after cleanup — Splash may fail to bind"

: > "$LOG_OUT"; : > "$LOG_ERR"
nohup splash "${SERVE_ARGS[@]}" > "$LOG_OUT" 2> "$LOG_ERR" &
SPLASH_PID=$!
echo "$SPLASH_PID" > "$SPLASH_PID_FILE"

info "Waiting for Splash to become ready (first model load downloads tens of GB)..."
READY=no
for _ in {1..90}; do
  if curl -sf "http://127.0.0.1:${SPLASH_PORT}/status" >/dev/null 2>&1; then
    info "Splash is ready (pid $SPLASH_PID)"; READY=yes; break
  fi
  if ! kill -0 "$SPLASH_PID" 2>/dev/null; then tail_logs_on_failure; error "Splash exited early — see logs above"; fi
  sleep 2
done
[[ $READY != yes ]] && { tail_logs_on_failure; error "Splash did not become ready in time"; }

# ── 1b. Model pairing check (warn only — never edits your config) ──
# The engine advertises exactly ONE slug: whatever it loaded. So opencode's
# default model must be that same slug, or the next session asks for a model
# this engine does not serve. This is why a stale ~/bin/start.sh silently
# served a different model than opencode.json.
check_model_pairing() {
  local advertised oc_model want
  advertised=$(curl -sf "http://127.0.0.1:${SPLASH_PORT}/v1/models" 2>/dev/null \
    | python3 -c "import json,sys; d=json.load(sys.stdin); print((d.get('data') or [{}])[0].get('id',''))" 2>/dev/null)
  if [[ -z "$advertised" ]]; then
    warn "could not read the advertised model slug from /v1/models — skipping the pairing check"
    return
  fi
  [[ "$advertised" != "$MODEL" ]] && warn "engine is serving '$advertised', but this script asked for '$MODEL'."
  oc_model=$(python3 -c "import json,pathlib,os; p=pathlib.Path(os.path.expanduser('~/.config/opencode/opencode.json')); print(json.loads(p.read_text()).get('model',''))" 2>/dev/null)
  if [[ -n "$oc_model" ]]; then
    want="${oc_model#splash/}"
    if [[ "$want" != "$advertised" ]]; then
      warn "opencode's default model is '$oc_model', but the engine only serves '$advertised'."
      info "  switch it to  splash/$advertised  (opencode /models, or the \"model\" key in ~/.config/opencode/opencode.json)"
      info "  for a different model: SERVE_MODEL=<slug> ./start.sh"
    else
      info "Model pairing OK: engine and opencode default both resolve to '$advertised'"
    fi
  fi
}
check_model_pairing

# ── 2. Start the dashboard ─────────────────────────────────────────
if [[ ${HEADLESS:-0} -eq 1 ]]; then
  info "Dashboard skipped (--headless)"
  DASH_UP=no
else
info "Starting Splash dashboard..."
if [[ ! -d "$DASH_DIR" ]]; then
  info "Cloning splash-dashboard..."
  git clone https://github.com/rickhuizinga/splash-dashboard.git "$DASH_DIR"
fi
if [[ -n "$DASH_PIN" ]]; then
  # Detached checkout of the pinned SHA — keeps an upstream HEAD change from
  # silently altering the dash.py flags this script depends on.
  git -C "$DASH_DIR" checkout --quiet --detach "$DASH_PIN" 2>/dev/null \
    || warn "dashboard pin checkout '$DASH_PIN' failed (offline or dirty tree?) — continuing with what's on disk"
fi
# Local cosmetic patch (see FIX PROTECTION at DASH_PIN above): present -> skip,
# absent + applies cleanly -> re-apply, no longer applies -> warn (drift). Never fatal.
DASH_FIX_PATCH="$HOME/resolve-ai-workflow/tools/splash-dashboard-title-fix.patch"
if [[ -f "$DASH_FIX_PATCH" ]]; then
  if grep -q 'document\.title = "Splash Engine' "$DASH_DIR/static/app.js" 2>/dev/null; then
    : # fix already present
  elif git -C "$DASH_DIR" apply --check "$DASH_FIX_PATCH" 2>/dev/null; then
    git -C "$DASH_DIR" apply "$DASH_FIX_PATCH" && info "dashboard title fix re-applied (checked-out content lacked it)"
  else
    warn "dashboard title-fix patch no longer applies cleanly (upstream drift?) — review $DASH_FIX_PATCH"
  fi
fi
kill_pidfile "$DASH_PID_FILE" "dashboard"
pkill -f "python3.*dash.py" 2>/dev/null || true
sleep 0.5
cd "$DASH_DIR"
if [[ -f "$DASH_DIR/start-dash.sh" ]]; then
  SPLASH_ENGINE_PORT="$SPLASH_PORT" nohup bash "$DASH_DIR/start-dash.sh" \
    --host 127.0.0.1 --port "$DASH_PORT" > "${HOME}/splash-dashboard.log" 2>&1 &
else
  # New-base dash.py dropped --no-engine-key (the engine key is proxied from
  # $SPLASH_API_KEY — unset = keyless engine, our case) and added the update
  # checker; --no-update-check keeps the UI's in-place-install button (gated on
  # the checker's verdict) out of reach of the pinned clone — updates go through
  # the SYNC PROCEDURE at DASH_PIN.
  DASH_ARGS=(--host 127.0.0.1 --port "$DASH_PORT" --engine-port "$SPLASH_PORT" --no-update-check)
  nohup python3 dash.py "${DASH_ARGS[@]}" > "${HOME}/splash-dashboard.log" 2>&1 &
fi
DASH_PID=$!   # via start-dash.sh this is the WRAPPER's pid; stop.sh backstops with a name sweep
echo "$DASH_PID" > "$DASH_PID_FILE"
sleep 2
DASH_UP=no
if kill -0 "$DASH_PID" 2>/dev/null; then
  info "Dashboard → http://127.0.0.1:${DASH_PORT}"
  DASH_UP=yes
else
  warn "Dashboard may have failed — see ~/splash-dashboard.log"
fi
fi   # end of --headless dashboard guard

# ── 2b. Metrics + Grafana (brew services; optional) ─────────────────
# Idempotent: running services are left alone, missing installs are skipped with
# a hint, never installed silently. One-time setup: brew install prometheus
# grafana, point Prometheus at localhost:$SPLASH_PORT/metrics, and provision
# Grafana (Grafana 13 needs [paths] provisioning + permitted_provisioning_paths
# for external dirs, or provisioning silently no-ops).
if [[ $OPEN_METRICS -eq 1 ]] && command -v brew >/dev/null 2>&1; then
  for svc in prometheus grafana; do
    if grep -q '"running": *true' <(brew services info "$svc" --json 2>/dev/null); then
      info "$svc already running."
    elif formulas="$(brew list --formula 2>/dev/null)"; then
      if grep -qx "$svc" <<<"$formulas"; then
        info "Starting $svc..."
        brew services start "$svc" || warn "brew services start $svc failed (see brew output above)"
      else
        info "$svc not installed — skipping metrics leg (brew install $svc to enable)."
      fi
    else
      warn "brew list FAILED — can't tell whether $svc is installed; skipping it."
      warn "If this recurs, run 'brew doctor'."
    fi
  done
  sleep 2
  if curl -sf http://127.0.0.1:3000/api/health >/dev/null 2>&1; then
    info "Grafana → http://127.0.0.1:3000/d/splash-overview   (Prometheus → http://127.0.0.1:9090)"
  else
    warn "Grafana not answering on :3000 yet — first start can take ~10 s."
  fi
fi

# ── 2c. Prismor dashboard (self-hosted, loopback; optional) ─────────
# `prismor dashboard` serves the local policy/verdicts/sessions viewer from
# ~/.prismor. Skipped in --headless (viewer-only leg, like the splash dash) and
# when the pinned CLI is absent (never installed silently).
if [[ $OPEN_PRISMOR_DASH -eq 1 && ${HEADLESS:-0} -ne 1 ]]; then
  if [[ -x "$PRISMOR_BIN" ]]; then
    info "Starting Prismor dashboard..."
    kill_pidfile "$PRISMOR_DASH_PID_FILE" "prismor dashboard"
    pkill -f "bin/prismor dashboard" 2>/dev/null || true
    nohup "$PRISMOR_BIN" dashboard --no-open --port "$PRISMOR_DASH_PORT" \
      --workspace "$HOME" > "${HOME}/prismor-dashboard.log" 2>&1 &
    echo "$!" > "$PRISMOR_DASH_PID_FILE"
    PRISMOR_UP=no
    for _ in {1..10}; do
      curl -sf "http://127.0.0.1:${PRISMOR_DASH_PORT}/" >/dev/null 2>&1 && { PRISMOR_UP=yes; break; }
      sleep 0.5
    done
    if [[ $PRISMOR_UP == yes ]]; then
      info "Prismor dashboard → http://127.0.0.1:${PRISMOR_DASH_PORT}"
      open "http://127.0.0.1:${PRISMOR_DASH_PORT}" 2>/dev/null || true
    else
      warn "Prismor dashboard not answering on :${PRISMOR_DASH_PORT} — see ~/prismor-dashboard.log"
    fi
  else
    info "prismor CLI not at $PRISMOR_BIN — skipping Prismor dashboard leg (PRISMOR_BIN=<path> to point elsewhere)."
  fi
fi

if [[ $DASH_UP == yes ]]; then
  open "http://127.0.0.1:${DASH_PORT}" 2>/dev/null || true
fi

# ── 3. MacMon TUI in a second Terminal window ──────────────────────
if [[ $OPEN_MACMON -eq 1 ]] && command -v macmon >/dev/null 2>&1 && ! pgrep -x macmon >/dev/null 2>&1; then
  info "Opening MacMon in a new Terminal window..."
  MACMON_BIN="$(command -v macmon)"
  osascript -e 'tell application "Terminal" to activate' \
            -e "tell application \"Terminal\" to do script \"$MACMON_BIN\"" >/dev/null 2>&1 || true
fi

# ── 4. Launch OpenCode (takes over the terminal) ───────────────────
# Replaces the old `splash claude` bridge; rationale: HARNESS-MIGRATION.md.
if [[ ${HEADLESS:-0} -eq 1 ]]; then
  info "OpenCode skipped (--headless); engine is up, script returns for scripted callers"
  exit 0
fi
info "Starting OpenCode (project: $PROJECT_DIR)..."
cd "$PROJECT_DIR" 2>/dev/null || warn "PROJECT_DIR '$PROJECT_DIR' missing — starting OpenCode where we are"
sleep 3
exec opencode
