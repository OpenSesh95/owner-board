# Owner Board

🎯 **TL;DR** — A two-way terminal board for everything owed to you: one Bash script renders a priority-scored list (age + miss-history + deadline), and you act on items by stable alias — approve, no, done, defer, comment. Acts land in an append-only outbox as rulings of record; your own sync job applies them. No daemon, no database, no dependencies beyond Bash and coreutils.

## 🧭 What it does · read + write
- **Read** — every open item, scored `age_days + surfaced×3 (+25 overdue, +12 due ≤7d)`, sorted highest first, with KPI header (open by category, oldest, due ≤7d, pending-sync, cleared %) and sync liveness: `OK / LATE / DEAD`.
- **Write** — address an item by its **stable alias** (derived from the id alone, never row position), full id, or row number; then `a` approve · `n` no · `x` done · `d` defer · `c` comment. The item strikes instantly (optimistic overlay) into a PENDING tail.
- **Undo** — `u` retracts any act your sync job has not applied yet. Retract is a new line in the outbox, never an edit.
- **Freeze** — a render computes one sorted snapshot; a selection resolves strictly against that snapshot, so no re-sort can move the item under your fingers mid-act.

## 🏗️ Architecture

A producer you own writes the items file; `board.sh` renders it and appends your acts to an outbox; your sync job applies them and leaves a marker the board reads back.

```mermaid
flowchart LR
  P[Your producer<br/>cron / script / agent] -->|writes| I[board-items.tsv]
  I --> B[board.sh<br/>score · sort · render]
  B -->|"a / n / x / d / c · u retract"| O[owner-outbox.jsonl<br/>append-only]
  O -.->|pending overlay| B
  O --> S[Your sync job<br/>only writer that applies acts]
  S -->|rewrites| I
  S -->|marker + log| M[board-sync.txt<br/>board-cleared.log]
  M --> B
```

The board never edits the items file. That single-writer split is the whole design: the terminal records intent, your sync job owns state, and the sync marker tells the board which acts are still pending (with a 120s grace floor, so a just-made act is never mistaken for applied).

## 📄 Data format · 4 plain files

Items, one pipe-delimited row per item (`examples/board-items.tsv`):

```
id|added|due|category|surfaced|title|context|gate
apr-12|2026-01-05|2026-01-20|RULING|2|Approve the Q1 budget|finance packet|you
```

- `added` / `due` are `YYYY-MM-DD` (`due` may be `-`); `surfaced` is how many times the item has been shown and missed — it feeds the score.
- Categories in the header counts: `RULING · TAP · HAND · INPUT` (any other category still lists and scores).
- Outbox lines are JSONL: `{"ts":…,"id":…,"action":"approve|no|done|defer|comment|retract","days":…,"note":…,"via":"terminal"}`.
- `board-sync.txt` first line: epoch seconds of the last sync. `board-cleared.log`: one line per cleared item (drives the cleared %).

## 🚀 Usage

```bash
# try it on the bundled sample data (nothing real is touched)
OWNER_BOARD_DIR="$(mktemp -d)" bash -c '
  cp examples/board-items.tsv "$OWNER_BOARD_DIR/"
  ./board.sh --once     # one snapshot to stdout
  ./board.sh            # interactive: alias + Enter, then a/n/x/d/c · u undo · p passive
'

# real use: point it at your own files
export OWNER_BOARD_DIR="$HOME/.owner-board"   # default
./board.sh
```

Config is env-only: `OWNER_BOARD_DIR`, or per-file `OWNER_BOARD_ITEMS` / `OWNER_BOARD_OUTBOX` / `OWNER_BOARD_CLEARED` / `OWNER_BOARD_SYNC`; `OWNER_BOARD_NO_CLEAR=1` for pipes and status bars. `--once` renders a single snapshot and exits — handy for tmux status lines and smoke tests.

## 🛡️ Safety
- **Append-only writes.** The board only appends to the outbox; it never edits or deletes your items, cleared log, or sync marker. Worst case, delete the outbox and nothing happened.
- **No network, no credentials, no telemetry.** Plain files in a directory you choose; sample data only in this repo.
- **Undo until applied.** Any unapplied act can be retracted with `u`; applied acts are your sync job's business, by design.
- **Portable.** Bash 3.2-safe (no associative arrays), macOS BSD and Linux GNU `date` both handled.

## 🧪 Tests

```bash
bash tests/smoke.sh   # fake env + sample data in a temp dir; asserts render, scoring order, outbox act, retract
```

## 📜 License

Apache-2.0. See `LICENSE`.
