#!/bin/bash
# stop.sh (installed as ~/bin/stop.sh, linked at ~/stop.sh)
# Cleanly shuts down Splash, the dashboard, and related processes.
# Model-agnostic: it stops whichever model is running; start.sh --muse selects the backup.

set -euo pipefail

SPLASH_PID_FILE="${HOME}/.splash.pid"
SPLASH_PID_FILE_ALT="${HOME}/.splash-server.pid"
DASH_PID_FILE="${HOME}/.splash-dashboard.pid"
PRISMOR_DASH_PID_FILE="${HOME}/.prismor-dashboard.pid"

info()  { echo "→ $*"; }
warn()  { echo "⚠ $*"; }

# ── 1. Stop Splash (handles both pid-file spellings) ───────────────
info "Stopping Splash..."
stopped=no
for pf in "$SPLASH_PID_FILE" "$SPLASH_PID_FILE_ALT"; do
  if [[ -f "$pf" ]]; then
    pid=$(cat "$pf" 2>/dev/null || true)
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
      for _ in {1..10}; do
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.5
      done
      kill -9 "$pid" 2>/dev/null || true
      info "Splash stopped (pid $pid)"
      stopped=yes
    else
      warn "Pid file $pf present but process not running"
    fi
    rm -f "$pf"
  fi
done
if [[ $stopped == no ]]; then
  # Fallback: kill by name (also catches the serve-native engine child
  # and any instance an agent session spawned without a pid file)
  if pkill -f "splash serve" 2>/dev/null; then
    info "Splash stopped (by process name)"
  else
    info "Splash was not running"
  fi
fi

# Unconditional: the supervisor (python … -m server.server) RESPAWNS engine
# children with whatever args it was launched with, so killing only children
# leaves a stale-args engine bound to the port. The bracket stops -f from
# matching this pkill's own command line. start.sh sweeps the same pattern
# before launching.
if pkill -f -- "-m server[.]server" 2>/dev/null; then
  info "Splash supervisor stopped (it respawns engine children)"
fi

# ── 2. Stop Dashboard ──────────────────────────────────────────────
info "Stopping dashboard..."
if [[ -f "$DASH_PID_FILE" ]]; then
  pid=$(cat "$DASH_PID_FILE" 2>/dev/null || true)
  if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
    kill "$pid" 2>/dev/null || true
    sleep 0.5
    kill -9 "$pid" 2>/dev/null || true
    info "Dashboard stopped (pid $pid)"
  else
    warn "Dashboard pid file present but process not running"
  fi
  rm -f "$DASH_PID_FILE"
fi
# Unconditional backstop: when the dashboard was launched via start-dash.sh the
# pid file holds the wrapper's pid, and killing the wrapper can orphan the real
# dash.py child. Sweep by name as well — no-op when nothing matches. This also
# covers stale pid files, which the old elif-branch skipped entirely.
if pkill -f "python3.*dash.py" 2>/dev/null; then
  info "Dashboard child processes swept (by process name)"
fi

# ── 2a. Stop Prismor dashboard (viewer only — Prismor's hooks need no process) ──
if [[ -f "$PRISMOR_DASH_PID_FILE" ]]; then
  pid=$(cat "$PRISMOR_DASH_PID_FILE" 2>/dev/null || true)
  if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
    kill "$pid" 2>/dev/null || true
    sleep 0.5
    kill -9 "$pid" 2>/dev/null || true
    info "Prismor dashboard stopped (pid $pid)"
  fi
  rm -f "$PRISMOR_DASH_PID_FILE"
fi
pkill -f "bin/prismor dashboard" 2>/dev/null || true

# ── 2b. Stop the metrics leg (Prometheus + Grafana brew services) ───
if command -v brew >/dev/null 2>&1; then
  for svc in prometheus grafana; do
    if grep -q '"running": *true' <(brew services info "$svc" --json 2>/dev/null); then
      info "Stopping $svc..."
      brew services stop "$svc" >/dev/null 2>&1 || warn "brew services stop $svc failed"
    fi
  done
fi

# ── 3. Agent harness note ──────────────────────────────────────────────────
# OpenCode is an interactive terminal session — quit it with Ctrl+C//exit in its
# window. There is no harness side-process to sweep (the old `splash claude`
# bridge leg was removed with the 2026-11-16 harness switch, see HARNESS-MIGRATION.md).

info "Done. Splash and dashboard are shut down."
info "(DaVinci Resolve was left running — close it manually if desired.)"
