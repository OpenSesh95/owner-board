#!/usr/bin/env bash
# Smoke test: fake env + generated sample data in a temp dir. No live files touched.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export OWNER_BOARD_DIR="$TMP/board" OWNER_BOARD_NO_CLEAR=1
mkdir -p "$OWNER_BOARD_DIR"

# dates relative to today so scoring assertions hold whenever this runs
d() { date -d "$1 days ago" +%F 2>/dev/null || date -v-"$1"d +%F; }
f() { date -d "$1 days" +%F 2>/dev/null || date -v+"$1"d +%F; }
cat > "$OWNER_BOARD_DIR/board-items.tsv" <<EOF
apr-12|$(d 10)|$(d 2)|RULING|2|Approve the Q1 budget|finance packet|you
tap-7|$(d 1)|-|TAP|0|Renew the domain|registrar notice|registrar
inp-21|$(d 3)|$(f 3)|INPUT|1|Pick an offsite date|three options|team lead
EOF
echo "cleared-one" > "$OWNER_BOARD_DIR/board-cleared.log"
date +%s > "$OWNER_BOARD_DIR/board-sync.txt"

out="$("$ROOT/board.sh" --once)"
echo "$out"
grep -q "OWNER BOARD" <<<"$out"
grep -q "OPEN 3" <<<"$out"
grep -q "sync OK" <<<"$out"
grep -q "OVERDUE" <<<"$out"
# overdue + oldest item (A12) must sort first
first="$(grep -m1 -E '^\s+1\.' <<<"$out")"
grep -q "\[A12\]" <<<"$first"

# act flow: select alias A12, approve with a note; then check the outbox line
printf 'A12\na\nlooks good\nq\n' | timeout 6 "$ROOT/board.sh" >/dev/null 2>&1 || true
grep -q '"id":"apr-12","action":"approve"' "$OWNER_BOARD_DIR/owner-outbox.jsonl"
grep -q '"note":"looks good"' "$OWNER_BOARD_DIR/owner-outbox.jsonl"

# pending overlay: approved item now sits in the PENDING tail, open count drops
out2="$("$ROOT/board.sh" --once)"
grep -q "PENDING" <<<"$out2"
grep -q "OPEN 2" <<<"$out2"

"$ROOT/board.sh" --help | grep -q "Usage: board.sh"
echo "SMOKE PASS"
