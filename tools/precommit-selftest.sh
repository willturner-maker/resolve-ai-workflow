#!/usr/bin/env bash
# precommit-selftest.sh — protects the seal gate itself.
#
# The benchmarks-repo pattern (grader_selftest) applied to precommit-scan: the
# scan has 8 deny rules + a growing allowlist, and one broken rule or one over-
# broad allowlist regex would silently publish what the gate exists to keep out.
# This selftest exercises the --commit-msg path (no index side effects) with
# fixture messages and asserts:
#   - every deny rule FIRES on a matching fixture (blocked, right rule name)
#   - every allowlist entry BYPASSES its known-good match (clean)
#   - the allowlist does NOT mask a real secret shape (key-format still blocked)
#   - a clean control stays clean
#
# Machine-local deny terms (.git/info/precommit-terms) could in theory touch a
# fixture — fixtures use synthetic strings only (RFC-2606 example.com, invented
# volume/user names), so collision is not a practical concern.
#
# Run: bash tools/precommit-selftest.sh   (from the repo root; CI runs it too)
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2
SCAN=tools/precommit-scan.sh
[[ -f "$SCAN" ]] || { echo "FAIL: $SCAN not found"; exit 1; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0

expect_blocked() { # label fixture-content rule-name
  printf '%s\n' "$2" > "$TMP/msg"
  local out rc
  out=$(bash "$SCAN" --commit-msg "$TMP/msg" 2>&1); rc=$?
  if (( rc != 0 )) && grep -qF "[$3]" <<<"$out"; then
    pass=$((pass + 1)); echo "ok   — blocked as [$3]: $1"
  else
    fail=$((fail + 1)); echo "FAIL — expected blocked [$3]: $1 (rc=$rc)"
    head -3 <<<"$out" | sed 's/^/       /'
  fi
}

expect_clean() { # label fixture-content
  printf '%s\n' "$2" > "$TMP/msg"
  local out rc
  out=$(bash "$SCAN" --commit-msg "$TMP/msg" 2>&1); rc=$?
  if (( rc == 0 )); then
    pass=$((pass + 1)); echo "ok   — clean: $1"
  else
    fail=$((fail + 1)); echo "FAIL — expected clean: $1 (rc=$rc)"
    head -3 <<<"$out" | sed 's/^/       /'
  fi
}

echo "precommit-selftest: rules must fire"
expect_blocked "home-path"      "config at /Users/SomePerson/dir/file.txt"            home-path
expect_blocked "named-volume"   "data on /Volumes/SomeVolume/results"                 named-volume
expect_blocked "camera-filename" "clip A00123.MOV referenced in the record"           camera-filename
expect_blocked "credential-assignment" 'api_key = "abc123def456ghi789"'               credential-assignment
expect_blocked "key-format"     "token sk-abcdefghijklmnop1234 leaked"                key-format
expect_blocked "private-key-block" "-----BEGIN RSA PRIVATE KEY-----"                  private-key-block
expect_blocked "secret-file-path" "copy .netrc to the server"                         secret-file-path
expect_blocked "email"          "ping dev@example.com for access"                     email

echo "precommit-selftest: allowlist must bypass"
expect_clean "placeholder volume convention"  "bench at /Volumes/YourBench/results"
expect_clean "commit trailer"                 "  Co-Authored-By: Someone <someone@example.com>"
expect_clean "scanner rules-table line"       'secret-file-path|(\.claude\.json|brave-keys\.json|\.netrc)'
expect_clean ".claude.json filename"          "reads the .claude.json config at runtime"
expect_clean "brave-keys.json filename"       "key file brave-keys.json (mode 600)"
expect_clean "/home/user example path"        "model wrote /home/user/project/file.py"

echo "precommit-selftest: controls"
expect_clean "clean control"                  "ordinary commit message about the launcher"
expect_blocked "allowlist does NOT mask a real key" "leaked sk-ABCDEFGHIJKLMNOPQRSTUVWXYZ99" key-format

echo
echo "precommit-selftest: $pass passed, $fail failed"
(( fail == 0 )) || exit 1
