#!/usr/bin/env bash
# board.sh — Owner Board: a two-way, priority-scored terminal board.
# READ: everything owed to you, priority-scored (age + miss-history + deadline), with KPIs,
#       sync liveness (OK / LATE / DEAD), and an optimistic PENDING tail.
# WRITE: address an item by its STABLE ALIAS (or full id, or row number), act on it
#        (a approve · n no · x done · d defer · c comment) — the act lands in the outbox as a ruling
#        of record; the item strikes instantly (optimistic overlay) and your sync job (e.g. every 30m)
#        is the only writer that applies it to the items file. `u` retracts an unapplied act.
# FREEZE: a render computes one sorted snapshot ($SORTED); a selection resolves strictly against that
#        snapshot and no re-render/re-sort can occur while an act or undo prompt is open (blocking reads).
# Files (in $OWNER_BOARD_DIR, default ~/.owner-board):
#        board-items.tsv (producer-written) · owner-outbox.jsonl (terminal-written,
#        append-only — retract is a line, never an edit) · board-cleared.log + board-sync.txt
#        (written by your sync job). Override any path via OWNER_BOARD_ITEMS / _OUTBOX /
#        _CLEARED / _SYNC. OWNER_BOARD_NO_CLEAR=1 disables screen clearing (tests, pipes).
# bash 3.2 safe: no associative arrays, no ${var^^}. Works on macOS (BSD date) and Linux (GNU date).
DIR=${OWNER_BOARD_DIR:-$HOME/.owner-board}
ITEMS=${OWNER_BOARD_ITEMS:-$DIR/board-items.tsv}
OUTBOX=${OWNER_BOARD_OUTBOX:-$DIR/owner-outbox.jsonl}
CLEARED=${OWNER_BOARD_CLEARED:-$DIR/board-cleared.log}
SYNCF=${OWNER_BOARD_SYNC:-$DIR/board-sync.txt}
mkdir -p "$DIR" "$(dirname "$ITEMS")" "$(dirname "$OUTBOX")" "$(dirname "$CLEARED")" "$(dirname "$SYNCF")"
touch "$ITEMS" "$OUTBOX" "$CLEARED" "$SYNCF"
TMPD=/tmp/boardv3.$$
mkdir -p "$TMPD"
RETRACTED_F=$TMPD/retracted; PCLEAR_F=$TMPD/pclear; PENDKIND_F=$TMPD/pendkind

C_RED=$(printf '\033[31;1m'); C_YEL=$(printf '\033[33m'); C_DIM=$(printf '\033[2m'); C_STK=$(printf '\033[2;9m'); C_OFF=$(printf '\033[0m')

esc() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }
epoch_of() { date -d "$1 00:00:00" +%s 2>/dev/null || date -j -f '%Y-%m-%d %H:%M:%S' "$1 00:00:00" +%s 2>/dev/null || date +%s; }
ts_epoch() { date -d "${1:0:10} ${1:11:8}" +%s 2>/dev/null || date -j -f '%Y-%m-%dT%H:%M:%S' "${1:0:19}" +%s 2>/dev/null || echo 0; }
fmt_epoch() { date -d "@$1" '+%H:%M' 2>/dev/null || date -r "$1" '+%H:%M' 2>/dev/null || echo '??:??'; }
now_iso() { date '+%Y-%m-%dT%H:%M:%S%z'; }
bar() { local p=$1 i filled=$(( $1 * 20 / 100 )) s=''; for ((i=0;i<20;i++)); do [ $i -lt $filled ] && s+='█' || s+='░'; done; printf '%s' "$s"; }
json_get() { printf '%s' "$1" | sed -n 's/.*"'"$2"'":"\([^"]*\)".*/\1/p'; }

# alias_of <id> -> short stable code, derived from the id alone (never from row position).
# first letter of seg1 + seg1 digits, else seg2 (full if all-digits, else first letter + its digits).
alias_of() {
  local id=$1 s1 rest s2 a d1 d2
  s1=${id%%-*}; rest=${id#*-}; [ "$rest" = "$id" ] && rest=''
  s2=${rest%%-*}
  a=$(printf '%s' "${s1:0:1}" | tr 'a-z' 'A-Z')
  d1=$(printf '%s' "$s1" | tr -cd '0-9')
  if [ -n "$d1" ]; then a="$a$d1"
  elif [ -n "$s2" ]; then
    case "$s2" in *[!0-9]*) a="$a$(printf '%s' "${s2:0:1}" | tr 'a-z' 'A-Z')"; d2=$(printf '%s' "$s2" | tr -cd '0-9'); [ -n "$d2" ] && a="$a$d2" ;;
    *) a="$a$s2" ;; esac
  fi
  printf '%s' "$a"
}

# scan_outbox: fold the outbox over the sync marker. Sets MARKER, SYNCSTATE, SYNCAGE_MIN, ETA_STR,
# and the pending maps: PCLEAR_F (id|action, latest unretracted clearing act still unapplied),
# PENDKIND_F (id|kind, latest unapplied act of any kind). An act counts as unapplied when its epoch is
# newer than the last sync marker, or it is younger than the 120s grace floor (the sync never applies
# an act <120s old, so a young act is guaranteed unapplied even if the marker just moved).
scan_outbox() {
  MARKER=0
  if [ -s "$SYNCF" ]; then MARKER=$(head -1 "$SYNCF" | tr -cd '0-9'); MARKER=${MARKER:-0}; fi
  local now; now=$(date +%s)
  : > "$RETRACTED_F"; : > "$PCLEAR_F"; : > "$PENDKIND_F"
  local line a t
  while IFS= read -r line; do
    a=$(json_get "$line" action); [ "$a" = 'retract' ] || continue
    t=$(json_get "$line" target); [ -n "$t" ] && printf '%s\n' "$t" >> "$RETRACTED_F"
  done < "$OUTBOX"
  while IFS= read -r line; do
    a=$(json_get "$line" action); [ "$a" = 'retract' ] && continue
    t=$(json_get "$line" ts); local te; te=$(ts_epoch "$t")
    grep -qx "$t" "$RETRACTED_F" && continue
    if [ "$te" -gt "$MARKER" ] || [ $((now - te)) -lt 120 ]; then
      local id; id=$(json_get "$line" id); [ -z "$id" ] && continue
      grep -v "^$id|" "$PENDKIND_F" > "$TMPD/pk" 2>/dev/null; mv "$TMPD/pk" "$PENDKIND_F"
      printf '%s|%s\n' "$id" "$a" >> "$PENDKIND_F"
      case "$a" in approve|no|done)
        grep -v "^$id|" "$PCLEAR_F" > "$TMPD/pc" 2>/dev/null; mv "$TMPD/pc" "$PCLEAR_F"
        printf '%s|%s\n' "$id" "$a" >> "$PCLEAR_F" ;;
      esac
    fi
  done < "$OUTBOX"
  SYNCAGE_MIN=$(( (now - MARKER) / 60 ))
  if [ "$MARKER" -eq 0 ]; then SYNCSTATE='never'
  elif [ "$SYNCAGE_MIN" -le 45 ]; then SYNCSTATE='OK'
  elif [ "$SYNCAGE_MIN" -le 90 ]; then SYNCSTATE='LATE'
  else SYNCSTATE='DEAD'; fi
  local nxt=$((MARKER + 1800))
  if [ "$MARKER" -eq 0 ] || [ "$nxt" -le "$now" ]; then ETA_STR='imminent'; else ETA_STR="~$(fmt_epoch "$nxt")"; fi
}

pend_action() { grep "^$1|" "$PCLEAR_F" 2>/dev/null | tail -1 | cut -d'|' -f2; }
pend_kind() { grep "^$1|" "$PENDKIND_F" 2>/dev/null | tail -1 | cut -d'|' -f2; }

render() {
  scan_outbox
  local now today; now=$(date +%s); today=$(date +%F)
  local open=0 rul=0 tap=0 hand=0 inp=0 cleared_total=0 due7=0 pend=0
  cleared_total=$(grep -c . "$CLEARED" 2>/dev/null); cleared_total=${cleared_total:-0}
  local rows=''
  while IFS='|' read -r id added due cat surf title ctx gate; do
    [ -z "$id" ] && continue
    local age=$(( (now - $(epoch_of "$added")) / 86400 ))
    local score=$(( age + surf * 3 )) mark=''
    [ "$surf" -ge 3 ] && mark+='▲'
    if [ "$due" != '-' ]; then
      local dd=$(( ($(epoch_of "$due") - now) / 86400 ))
      if [ $dd -lt 0 ]; then score=$((score+25)); mark+=' ⏰OVERDUE'; due7=$((due7+1));
      elif [ $dd -le 7 ]; then score=$((score+12)); mark+=' ⏳'; due7=$((due7+1)); fi
    fi
    rows+=$(printf '%06d|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' "$score" "$id" "$cat" "$age" "$surf" "$mark" "$title" "$ctx" "$gate" "$(alias_of "$id")")$'\n'
  done < "$ITEMS"
  SORTED=$(printf '%s' "$rows" | sort -rn)
  # display pass over the frozen snapshot: struck items fall to the PENDING tail, the rest are numbered
  local main='' tail='' n=0 line id cat age surf mark title ctx gate als pa pk
  while IFS='|' read -r _ id cat age surf mark title ctx gate als; do
    [ -z "$id" ] && continue
    [ "$age" -gt "$OLDEST_AGE" ] && OLDEST_AGE=$age
    pa=$(pend_action "$id")
    if [ -n "$pa" ]; then
      pend=$((pend+1))
      tail+=$(printf '  %s✕ [%s] %s — %s · applies by %s · u retracts%s\n' "$C_STK" "$als" "$title" "$pa" "$ETA_STR" "$C_OFF")$'\n'
    else
      case "$cat" in RULING) rul=$((rul+1));; TAP) tap=$((tap+1));; HAND) hand=$((hand+1));; INPUT) inp=$((inp+1));; esac
      open=$((open+1)); n=$((n+1))
      pk=$(pend_kind "$id")
      [ -n "$pk" ] && { mark="$mark ◐$pk-pending"; pend=$((pend+1)); }
      main+=$(printf '  %2d. [%s] %s [%s · %sd · surfaced ×%s]%s\n        %s → %s\n' "$n" "$als" "$title" "$cat" "$age" "$surf" "$mark" "$ctx" "$gate")$'\n'
    fi
  done <<EOF2
$SORTED
EOF2
  OPEN_N=$open; PEND_N=$pend
  local denom=$(( cleared_total + open + pend )); local pct=0; [ $denom -gt 0 ] && pct=$(( cleared_total * 100 / denom ))
  local syncprint
  case "$SYNCSTATE" in
    OK) syncprint="sync OK · ${SYNCAGE_MIN}m ago · next $ETA_STR" ;;
    LATE) syncprint="${C_YEL}sync LATE · ${SYNCAGE_MIN}m ago${C_OFF} · next $ETA_STR" ;;
    DEAD) syncprint="${C_RED}SYNC DEAD · ${SYNCAGE_MIN}m ago${C_OFF} · next $ETA_STR" ;;
    *) syncprint='sync never · next imminent' ;;
  esac
  [ -t 1 ] && [ -z "${OWNER_BOARD_NO_CLEAR:-}" ] && clear
  printf '════════ OWNER BOARD · two-way · %s ════════\n' "$(date '+%a %Y-%m-%d %H:%M:%S %Z')"
  printf '  OPEN %s  ·  RULING %s · TAP %s · HAND %s · INPUT %s  ·  oldest %dd  ·  due≤7d %s  ·  pending-sync %s\n' "$open" "$rul" "$tap" "$hand" "$inp" "$OLDEST_AGE" "$due7" "$pend"
  printf '  cleared %s  [%s] %s%%   ·   %s   ·   your terminal acts are recorded in the outbox\n\n' "$cleared_total" "$(bar $pct)" "$pct" "$syncprint"
  printf '%s' "$main"
  if [ -n "$tail" ]; then printf '\n  ── PENDING (struck — yours, awaiting sync) ──\n%s' "$tail"; fi
  printf '\n  ACT: type an ALIAS (or number / id) + Enter, then  a approve · n no · x done · d defer · c comment   ·   u undo\n'
  printf '  cmd (alias · number · u · r refresh · p passive display): '
}
OLDEST_AGE=0

# resolve a selection (number | alias | full id) against the FROZEN $SORTED snapshot; struck items are
# addressable by alias/id only. Prints the snapshot line, or nothing. The row counter rides a temp file
# because the loop runs in a pipeline subshell.
resolve() {
  local sel=$1
  : > "$TMPD/n"
  printf '%s\n' "$SORTED" | while IFS= read -r line; do
    [ -z "$line" ] && continue
    local id als n
    id=$(printf '%s' "$line" | cut -d'|' -f2); als=$(printf '%s' "$line" | cut -d'|' -f10)
    if [ -n "$(pend_action "$id")" ]; then
      if [ "$sel" = "$als" ] || [ "$sel" = "$id" ]; then printf '%s' "$line"; return; fi
      continue
    fi
    n=$(cat "$TMPD/n" 2>/dev/null); n=$(( ${n:-0} + 1 )); printf '%s' "$n" > "$TMPD/n"
    if [ "$sel" = "$n" ] || [ "$sel" = "$als" ] || [ "$sel" = "$id" ]; then printf '%s' "$line"; return; fi
  done
}

act() { # $1=selection as typed
  local sel=$1 line id title ctx gate als
  line=$(resolve "$sel")
  if [ -z "$line" ]; then
    # case-insensitive alias retry
    local up; up=$(printf '%s' "$sel" | tr 'a-z' 'A-Z'); [ "$up" != "$sel" ] && line=$(resolve "$up")
  fi
  [ -z "$line" ] && { echo '  no such item (use the alias in [brackets], a number, or the id)'; sleep 1; return; }
  id=$(printf '%s' "$line" | cut -d'|' -f2); title=$(printf '%s' "$line" | cut -d'|' -f7)
  ctx=$(printf '%s' "$line" | cut -d'|' -f8); gate=$(printf '%s' "$line" | cut -d'|' -f9); als=$(printf '%s' "$line" | cut -d'|' -f10)
  if [ -n "$(pend_action "$id")" ]; then echo "  [$als] already struck and pending sync — u retracts it"; sleep 1; return; fi
  printf '\n  ▸ [%s] %s\n  action (a/n/x/d/c, Enter=back): ' "$als" "$title"; read -r a; [ -z "$a" ] && return
  local actname='' extra=''
  case "$a" in
    a) actname=approve ;;
    n) actname=no ;;
    x) actname=done ;;
    d) actname=defer; printf '  defer how many days? '; read -r extra ;;
    c) actname=comment ;;
    *) echo '  unknown action'; sleep 1; return ;;
  esac
  local note=''
  if [ "$actname" != 'defer' ]; then printf '  note (optional, Enter to skip): '; read -r note; fi
  printf '{"ts":"%s","id":"%s","action":"%s","days":"%s","note":"%s","via":"terminal"}\n' \
    "$(now_iso)" "$id" "$actname" "$(esc "$extra")" "$(esc "$note")" >> "$OUTBOX"
  scan_outbox
  case "$actname" in
    approve|no|done) printf '  ✓ [%s] struck · %s — routes: %s → %s · applies by %s · %s open · oldest %dd\n' "$als" "$actname" "$ctx" "$gate" "$ETA_STR" "$OPEN_N" "$OLDEST_AGE" ;;
    defer) printf '  ✓ [%s] defer +%sd recorded — routes: %s → %s · applies by %s · %s open · oldest %dd\n' "$als" "$extra" "$ctx" "$gate" "$ETA_STR" "$OPEN_N" "$OLDEST_AGE" ;;
    *) printf '  ✓ [%s] note recorded — routes: %s → %s · applies by %s · %s open · oldest %dd\n' "$als" "$ctx" "$gate" "$ETA_STR" "$OPEN_N" "$OLDEST_AGE" ;;
  esac
  sleep 2
}

undo() {
  scan_outbox
  local now; now=$(date +%s)
  : > "$TMPD/retractables"
  local line a t te id
  while IFS= read -r line; do
    a=$(json_get "$line" action); [ "$a" = 'retract' ] && continue
    t=$(json_get "$line" ts); te=$(ts_epoch "$t")
    grep -qx "$t" "$RETRACTED_F" && continue
    if [ "$te" -gt "$MARKER" ] || [ $((now - te)) -lt 120 ]; then
      id=$(json_get "$line" id)
      printf '%s|%s|%s|%s\n' "$t" "$id" "$a" "$(alias_of "$id")" >> "$TMPD/retractables"
    fi
  done < "$OUTBOX"
  local cnt; cnt=$(grep -c . "$TMPD/retractables" 2>/dev/null); cnt=${cnt:-0}
  if [ "$cnt" -eq 0 ]; then echo '  nothing retractable — every act is applied or already retracted'; sleep 1; return; fi
  printf '\n  RETRACTABLE (unapplied acts):\n'
  local i=0 rt rid ra rals
  while IFS='|' read -r rt rid ra rals; do i=$((i+1)); printf '   %d. [%s] %s · %s\n' "$i" "$rals" "$ra" "$rt"; done < "$TMPD/retractables"
  printf '  retract which number? (Enter=back): '; read -r pick; [ -z "$pick" ] && return
  local target; target=$(sed -n "${pick}p" "$TMPD/retractables")
  [ -z "$target" ] && { echo '  no such act'; sleep 1; return; }
  rt=$(printf '%s' "$target" | cut -d'|' -f1); rid=$(printf '%s' "$target" | cut -d'|' -f2)
  ra=$(printf '%s' "$target" | cut -d'|' -f3); rals=$(printf '%s' "$target" | cut -d'|' -f4)
  printf '  retract [%s] %s from %s? (y/n): ' "$rals" "$ra" "$rt"; read -r yn
  [ "$yn" != 'y' ] && { echo '  kept'; sleep 1; return; }
  printf '{"ts":"%s","action":"retract","target":"%s","id":"%s","via":"terminal"}\n' "$(now_iso)" "$rt" "$rid" >> "$OUTBOX"
  printf '  ↩ retracted — [%s] %s will not be applied; the item is un-struck.\n' "$rals" "$ra"
  sleep 2
}

case "${1:-}" in
  --help|-h)
    cat <<'EOF'
Usage: board.sh [--once|--help]
  (no args)  interactive board: type an alias/number/id, then a/n/x/d/c; u undo; p passive; r refresh
  --once     render one snapshot to stdout and exit (smoke tests, status bars, pipes)
Config (env): OWNER_BOARD_DIR (default ~/.owner-board), OWNER_BOARD_ITEMS, OWNER_BOARD_OUTBOX,
  OWNER_BOARD_CLEARED, OWNER_BOARD_SYNC, OWNER_BOARD_NO_CLEAR=1
Items file: pipe-delimited rows  id|added|due|category|surfaced|title|context|gate
  added/due are YYYY-MM-DD (due may be -); surfaced is a miss count; see examples/.
EOF
    exit 0 ;;
  --once) OLDEST_AGE=0; OWNER_BOARD_NO_CLEAR=1 render; echo; exit 0 ;;
  '') : ;;
  *) echo "unknown argument: $1 (try --help)" >&2; exit 2 ;;
esac
MODE=interactive
while true; do
  OLDEST_AGE=0
  render
  if [ "$MODE" = passive ]; then
    read -t 30 -n 1 k && MODE=interactive
  else
    read -t 30 cmd || continue
    case "$cmd" in
      r|'') : ;;
      p|q) MODE=passive ;;
      u) undo ;;
      *) act "$cmd" ;;
    esac
  fi
done
