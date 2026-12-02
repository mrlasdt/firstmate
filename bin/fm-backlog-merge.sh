#!/usr/bin/env bash
# One-time migration into the shared task store: merge every local secondmate's
# own backlog into this primary home's data/backlog.md and record the owner of
# each moved task in data/backlog-owners.tsv (docs/configuration.md "Shared task
# store" owns the resulting contract).
#
# Usage: fm-backlog-merge.sh [--dry-run | --apply]
#
# --dry-run (the default) changes nothing and prints the whole plan:
#   MOVE     a task that goes into the main list owned by the mate
#   DUP      the same id with an identical task already in main; no second copy is
#            made and the owner becomes the mate
#   RENAME   the same id but a different task in main; the mate's task is renamed
#            <mate>-<id> (then -2, -3 ...) and its blocked-by links follow; the
#            body, hold, write-up link and decision record text move byte-exact
#   ALREADY  a task a previous run already merged
#   NEARDUP  a different id with the same title, or a near-identical id; both
#            tasks are kept and the pair is only flagged for a human to look at
#   SKIP     a mate that keeps its own list (remote route, legacy home without a
#            parent record, or a parent record that names another home)
# --apply backs up every list it will touch under
# data/backlog-merge-backup/<stamp>/ first, merges under the shared-store lock,
# appends each mate's done archive to the main archive, and leaves each mate list
# as the empty three-section scaffold. It is idempotent: a second run finds
# nothing to merge and writes nothing.
#
# It never drops a task: text outside task rows in a mate list (stray prose or an
# unknown section) and an unreadable list are errors that stop --apply with
# nothing written.
#
# FM_BACKLOG_MERGE_STAMP pins the backup directory name (default: the local
# date-time of the run).
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
REG="$DATA/secondmates.md"
MAIN_BACKLOG="$DATA/backlog.md"
MAIN_ARCHIVE="$DATA/done-archive.md"
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
# shellcheck source=bin/fm-shared-backlog-lib.sh
. "$SCRIPT_DIR/fm-shared-backlog-lib.sh"

MODE=dry
case "${1:-}" in
  '' | --dry-run) [ "$#" -le 1 ] || MODE=bad ;;
  --apply) MODE=apply; [ "$#" -eq 1 ] || MODE=bad ;;
  *) MODE=bad ;;
esac
if [ "$MODE" = bad ]; then
  echo "usage: fm-backlog-merge.sh [--dry-run | --apply]" >&2
  exit 1
fi

fail() { echo "error: $*" >&2; exit 1; }

# The primary home only: a secondmate home resolves to its parent's list and has
# nothing of its own to merge.
fm_shared_backlog_resolve "$DATA" || fail "${FM_BACKLOG_TRANSITION_ERROR:-untrusted shared backlog}"
[ -z "$FM_SHARED_BACKLOG_OWNER" ] && [ "${FM_SHARED_BACKLOG_DATA%/}" = "${DATA%/}" ] \
  || fail "run the merge from the primary home, not from a secondmate home"
[ -f "$MAIN_BACKLOG" ] && [ ! -L "$MAIN_BACKLOG" ] || fail "main backlog $MAIN_BACKLOG is missing or not a regular file"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/fm-backlog-merge.XXXXXX") || fail "cannot create a scratch directory"
cleanup() {
  rm -rf "$WORK"
  if [ "$FM_SHARED_BACKLOG_LOCK_DEPTH" -gt 0 ]; then fm_shared_backlog_lock_release; fi
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

# parse_list <file> <prefix>
# Splits a backlog into one file per task block under $WORK (<prefix>.<seq>, the
# row line plus its indented body, trailing blank lines dropped), prints a
# manifest "seq<TAB>section<TAB>id<TAB>normalized-title<TAB>title" on stdout, and
# writes any text that is not part of a task block to <prefix>.stray.
parse_list() {
  awk -v dir="$WORK" -v prefix="$2" '
    function rowid(s,   t) {
      if (match(s, /^- \[[ xX]\] [^ ]+ - /)) {
        t = substr(s, 1, RLENGTH); sub(/^- \[[ xX]\] /, "", t); sub(/ - $/, "", t); return t
      }
      if (match(s, /^- \*\*[^*]+\*\* - /)) {
        t = substr(s, 1, RLENGTH); sub(/^- \*\*/, "", t); sub(/\*\* - $/, "", t); return t
      }
      return ""
    }
    function rowrest(s,   t) {
      if (match(s, /^- \[[ xX]\] [^ ]+ - /)) return substr(s, RLENGTH + 1)
      if (match(s, /^- \*\*[^*]+\*\* - /)) return substr(s, RLENGTH + 1)
      return ""
    }
    function stray(msg) { print NR ": " msg > (dir "/" prefix ".stray") }
    BEGIN { sec = ""; inrow = 0; blanks = 0; seq = 0; out = "" }
    {
      line = $0
      if (line ~ /^## /) {
        inrow = 0; blanks = 0
        sec = substr(line, 4); sub(/[ \t]+$/, "", sec)
        if (tolower(sec) != "in flight" && tolower(sec) != "queued" && tolower(sec) != "done") stray("unknown section: " line)
        next
      }
      if (line ~ /^#/) { inrow = 0; blanks = 0; next }
      id = rowid(line)
      if (id != "") {
        if (out != "") close(out)
        seq++
        out = dir "/" prefix "." seq
        print line > out
        inrow = 1; blanks = 0
        rem = rowrest(line)
        title = rem
        t = tolower(rem)
        sub(/ blocked-by:.*$/, "", t)
        while (sub(/ *\([^()]*\) *$/, "", t)) { }
        gsub(/[ \t]+/, " ", t)
        if (sec == "") stray("task row outside any section: " line)
        printf "%d\t%s\t%s\t%s\t%s\n", seq, tolower(sec), id, t, title
        next
      }
      if (line ~ /^[ \t]*$/) { if (inrow) blanks++; next }
      if (inrow && line ~ /^[ \t]/) {
        for (i = 0; i < blanks; i++) print "" > out
        blanks = 0
        print line > out
        next
      }
      inrow = 0; blanks = 0
      stray("text outside a task: " line)
    }
    END { if (out != "") close(out) }
  ' "$1"
}

# Normalize an id for the near-duplicate comparison.
norm_id() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9'; }

# Rename the id of a block's row line and map its blocked-by ids; prints the
# block. rename_block <block-file> <old> <new> <mapfile of "old<TAB>new" lines>
emit_block() {
  awk -v oldid="$2" -v newid="$3" -v mapfile="$4" '
    function isid(c) { return c ~ /[A-Za-z0-9._-]/ }
    BEGIN {
      while ((getline l < mapfile) > 0) { n = index(l, "\t"); if (n > 0) map[substr(l, 1, n - 1)] = substr(l, n + 1) }
    }
    NR == 1 {
      line = $0
      if (newid != "" && newid != oldid) {
        if (match(line, /^- \[[ xX]\] [^ ]+ - /)) {
          pre = substr(line, 1, RLENGTH); rest = substr(line, RLENGTH + 1)
          sub(/ - $/, "", pre); sub(oldid "$", "", pre); line = pre newid " - " rest
        } else if (match(line, /^- \*\*[^*]+\*\* - /)) {
          rest = substr(line, RLENGTH + 1)
          line = "- **" newid "** - " rest
        }
      }
      p = index(line, "blocked-by:")
      if (p > 0) {
        head = substr(line, 1, p + 10); tail = substr(line, p + 11)
        run = ""; i = 1
        while (i <= length(tail) && substr(tail, i, 1) != "(") i++
        seg = substr(tail, 1, i - 1); after = substr(tail, i)
        res = ""; tok = ""
        for (j = 1; j <= length(seg) + 1; j++) {
          c = (j <= length(seg)) ? substr(seg, j, 1) : ""
          if (c != "" && isid(c)) { tok = tok c }
          else {
            if (tok != "") { res = res ((tok in map) ? map[tok] : tok); tok = "" }
            res = res c
          }
        }
        line = head res after
      }
      print line
      next
    }
    { print }
  ' "$1"
}

backup_one() {  # <label> <file>
  [ -e "$2" ] || return 0
  mkdir -p "$BACKUP_DIR/$1" || return 1
  cp -p "$2" "$BACKUP_DIR/$1/$(basename "$2")"
}

# ---------------------------------------------------------------- plan
MAIN_MAN="$WORK/main.man"
parse_list "$MAIN_BACKLOG" main > "$MAIN_MAN"
if [ -s "$WORK/main.stray" ]; then
  echo "note: the main list has text outside tasks (left untouched):" >&2
  sed 's/^/  /' "$WORK/main.stray" >&2
fi

# PLAN: id<TAB>owner<TAB>blockfile (main tasks first, then planned moves), so a
# collision between two mates is detected like one with main.
PLAN="$WORK/plan.tsv"
: > "$PLAN"
while IFS="$(printf '\t')" read -r seq _sec id _norm _title; do
  printf '%s\t%s\t%s\n' "$id" "$(fm_shared_backlog_owner_of "$DATA" "$id")" "$WORK/main.$seq" >> "$PLAN"
done < "$MAIN_MAN"

ACTIONS="$WORK/actions.tsv"   # action mate seq oldid newid section
: > "$ACTIONS"
REPORT="$WORK/report.txt"
: > "$REPORT"
ERRORS=0
MATES=""

plan_lookup() {  # <id> -> sets PLAN_OWNER PLAN_BLOCK, returns 1 when absent
  local line
  line=$(awk -F '\t' -v id="$1" '$1 == id { print; exit }' "$PLAN")
  [ -n "$line" ] || return 1
  PLAN_OWNER=$(printf '%s' "$line" | cut -f2)
  PLAN_BLOCK=$(printf '%s' "$line" | cut -f3)
}

plan_mate() {  # <mate-id> <home>
  local mate=$1 home=$2 backlog man seq sec id norm title newid n cand blk
  backlog="$home/data/backlog.md"
  if [ ! -f "$backlog" ] || [ -L "$backlog" ]; then
    printf 'SKIP     %s  no readable list at %s\n' "$mate" "$backlog" >> "$REPORT"
    return 0
  fi
  man="$WORK/$mate.man"
  parse_list "$backlog" "m.$mate" > "$man"
  if [ -s "$WORK/m.$mate.stray" ]; then
    ERRORS=$((ERRORS + 1))
    printf 'ERROR    %s  text that is not a task would be lost; fix %s first:\n' "$mate" "$backlog" >> "$REPORT"
    sed 's/^/           /' "$WORK/m.$mate.stray" >> "$REPORT"
    return 0
  fi
  MATES="$MATES $mate"
  : > "$WORK/rename.$mate"
  while IFS="$(printf '\t')" read -r seq sec id norm title; do
    blk="$WORK/m.$mate.$seq"
    if plan_lookup "$id"; then
      if cmp -s "$blk" "$PLAN_BLOCK"; then
        if [ "$PLAN_OWNER" = "$mate" ]; then
          printf 'ALREADY  %s  %s  already merged\n' "$mate" "$id" >> "$REPORT"
          printf 'ALREADY\t%s\t%s\t%s\t%s\t%s\n' "$mate" "$seq" "$id" "$id" "$sec" >> "$ACTIONS"
        else
          printf 'DUP      %s  %s  identical to the main task; no copy is made and %s becomes its owner\n' "$mate" "$id" "$mate" >> "$REPORT"
          printf 'DUP\t%s\t%s\t%s\t%s\t%s\n' "$mate" "$seq" "$id" "$id" "$sec" >> "$ACTIONS"
          awk -F '\t' -v id="$id" -v o="$mate" 'BEGIN{OFS="\t"} $1 == id { $2 = o } { print }' "$PLAN" > "$PLAN.n" && mv "$PLAN.n" "$PLAN"
        fi
        continue
      fi
      # Same id, different task: pick <mate>-<id>, -2, -3 ...
      n=1
      cand="$mate-$id"
      while :; do
        if plan_lookup "$cand"; then
          # A previous run may already have merged this renamed task.
          printf '%s\t%s\n' "$id" "$cand" > "$WORK/rename.one"
          emit_block "$blk" "$id" "$cand" "$WORK/rename.one" > "$WORK/rename.cmp"
          if [ "$PLAN_OWNER" = "$mate" ] && cmp -s "$WORK/rename.cmp" "$PLAN_BLOCK"; then
            printf 'ALREADY  %s  %s  already merged as %s\n' "$mate" "$id" "$cand" >> "$REPORT"
            printf 'ALREADY\t%s\t%s\t%s\t%s\t%s\n' "$mate" "$seq" "$id" "$cand" "$sec" >> "$ACTIONS"
            printf '%s\t%s\n' "$id" "$cand" >> "$WORK/rename.$mate"
            continue 2
          fi
          n=$((n + 1))
          cand="$mate-$id-$n"
          continue
        fi
        break
      done
      printf 'RENAME   %s  %s -> %s  a different task already uses the id %s in main; hold and write-up records keyed by the old id stay with the mate home\n' "$mate" "$id" "$cand" "$id" >> "$REPORT"
      printf 'RENAME\t%s\t%s\t%s\t%s\t%s\n' "$mate" "$seq" "$id" "$cand" "$sec" >> "$ACTIONS"
      printf '%s\t%s\n' "$id" "$cand" >> "$WORK/rename.$mate"
      printf '%s\t%s\t%s\n' "$cand" "$mate" "$blk" >> "$PLAN"
      newid=$cand
    else
      printf 'MOVE     %s  %s  [%s]  %s\n' "$mate" "$id" "$sec" "$title" >> "$REPORT"
      printf 'MOVE\t%s\t%s\t%s\t%s\t%s\n' "$mate" "$seq" "$id" "$id" "$sec" >> "$ACTIONS"
      printf '%s\t%s\t%s\n' "$id" "$mate" "$blk" >> "$PLAN"
      newid=$id
    fi
    # Near duplicates: another task with a different id and the same title, or
    # a near-identical id. Kept, never merged or dropped.
    local nid oid oth_id oth_norm oth_label
    nid=$(norm_id "$newid")
    while IFS="$(printf '\t')" read -r _s _sc oth_id oth_norm _t; do
      [ "$oth_id" != "$id" ] && [ "$oth_id" != "$newid" ] || continue
      oid=$(norm_id "$oth_id")
      oth_label=
      if [ -n "$norm" ] && [ "$oth_norm" = "$norm" ]; then
        oth_label="the same title"
      elif [ "$oid" = "$nid" ]; then
        oth_label="the same id apart from case and punctuation"
      elif [ "${#oid}" -ge 4 ] && [ "${#nid}" -ge 4 ] && { case "$nid" in "$oid"*) true ;; *) case "$oid" in "$nid"*) true ;; *) false ;; esac ;; esac; }; then
        oth_label="an id that is a prefix of the other"
      fi
      [ -n "$oth_label" ] || continue
      printf 'NEARDUP  %s  %s  looks like main task %s (%s); both are kept, review before relying on either\n' "$mate" "$newid" "$oth_id" "$oth_label" >> "$REPORT"
    done < "$MAIN_MAN"
  done < "$man"
}

TABX=$(printf '\t')
if [ -f "$REG" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in '- '*) ;; *) continue ;; esac
    secondmate_registry_parse_line "$line" || continue
    mate=$SECONDMATE_REGISTRY_ID
    home=$SECONDMATE_REGISTRY_HOME
    if [ "$SECONDMATE_REGISTRY_REMOTE" -eq 1 ]; then
      printf 'SKIP     %s  remote route; it keeps its own list\n' "$mate" >> "$REPORT"
      continue
    fi
    if [ ! -d "$home" ] || [ "$(cat "$home/.fm-secondmate-home" 2>/dev/null || true)" != "$mate" ]; then
      printf 'SKIP     %s  no seeded secondmate home at %s\n' "$mate" "$home" >> "$REPORT"
      continue
    fi
    if [ ! -e "$home/.fm-secondmate-parent" ]; then
      printf 'SKIP     %s  legacy home without a parent record; it keeps its own list\n' "$mate" >> "$REPORT"
      continue
    fi
    if ! fm_secondmate_parent_record_parse "$home/.fm-secondmate-parent"; then
      ERRORS=$((ERRORS + 1))
      printf 'ERROR    %s  unreadable parent record at %s/.fm-secondmate-parent\n' "$mate" "$home" >> "$REPORT"
      continue
    fi
    if [ "$FM_SECONDMATE_PARENT_ROUTE" != local ]; then
      printf 'SKIP     %s  remote route; it keeps its own list\n' "$mate" >> "$REPORT"
      continue
    fi
    if ! [ "$FM_SECONDMATE_PARENT_HOME" -ef "$FM_HOME" ]; then
      printf 'SKIP     %s  its parent record names another home (%s)\n' "$mate" "$FM_SECONDMATE_PARENT_HOME" >> "$REPORT"
      continue
    fi
    plan_mate "$mate" "$home"
  done < "$REG"
fi

MOVES=$(awk -F '\t' '$1 == "MOVE" || $1 == "RENAME" || $1 == "DUP" { n++ } END { print n + 0 }' "$ACTIONS")
LEFTOVER=$(awk -F '\t' '$1 == "ALREADY" { n++ } END { print n + 0 }' "$ACTIONS")
ARCHIVE_MATES=""
for mate in $MATES; do
  home=$(secondmate_registry_field "$REG" "$mate" home)
  if [ -s "$home/data/done-archive.md" ] && grep -q '[^[:space:]]' "$home/data/done-archive.md"; then
    ARCHIVE_MATES="$ARCHIVE_MATES $mate"
    printf 'ARCHIVE  %s  its done archive is appended to the main archive\n' "$mate" >> "$REPORT"
  fi
done

if [ "$MODE" = dry ]; then
  echo "fm-backlog-merge: dry run, nothing was changed"
else
  echo "fm-backlog-merge: apply"
fi
printf 'main list: %s (%s tasks)\n' "$MAIN_BACKLOG" "$(wc -l < "$MAIN_MAN" | tr -d ' ')"
cat "$REPORT"
printf 'summary: %s task(s) to merge, %s error(s)\n' "$MOVES" "$ERRORS"

[ "$ERRORS" -eq 0 ] || { echo "fm-backlog-merge: refusing; fix the errors above, nothing was written" >&2; exit 1; }
[ "$MODE" = apply ] || exit 0
if [ "$MOVES" -eq 0 ] && [ "$LEFTOVER" -eq 0 ] && [ -z "$ARCHIVE_MATES" ]; then
  echo "nothing to merge"
  exit 0
fi

# ---------------------------------------------------------------- apply
fm_shared_backlog_lock_acquire "$DATA" || fail "${FM_BACKLOG_TRANSITION_ERROR:-the shared backlog is locked}"

STAMP=${FM_BACKLOG_MERGE_STAMP:-$(date +%Y%m%dT%H%M%S)}
BACKUP_DIR="$DATA/backlog-merge-backup/$STAMP"
n=1
while [ -e "$BACKUP_DIR" ]; do n=$((n + 1)); BACKUP_DIR="$DATA/backlog-merge-backup/$STAMP-$n"; done
backup_one main "$MAIN_BACKLOG" || fail "cannot back up the main list"
backup_one main "$MAIN_ARCHIVE" || fail "cannot back up the main archive"
backup_one main "$(fm_shared_backlog_owners_file "$DATA")" || fail "cannot back up the owners file"
for mate in $MATES; do
  home=$(secondmate_registry_field "$REG" "$mate" home)
  backup_one "$mate" "$home/data/backlog.md" || fail "cannot back up the list of $mate"
  backup_one "$mate" "$home/data/done-archive.md" || fail "cannot back up the archive of $mate"
done
echo "backup: $BACKUP_DIR"

# Final text of every MOVE/RENAME block, grouped by destination section.
for s in in-flight queued closed; do : > "$WORK/ins.$s"; done
while IFS="$TABX" read -r action mate seq oldid newid sec; do
  case "$action" in MOVE | RENAME) ;; *) continue ;; esac
  case "$sec" in
    "in flight") dest=in-flight ;;
    queued) dest=queued ;;
    "done") dest=closed ;;
    *) fail "internal error: unexpected section $sec" ;;
  esac
  emit_block "$WORK/m.$mate.$seq" "$oldid" "$newid" "$WORK/rename.$mate" >> "$WORK/ins.$dest"
done < "$ACTIONS"

NEW_MAIN="$WORK/main.new"
awk -v w="$WORK" '
  function norm(s) { return tolower(s) }
  function slot(s) { s = norm(s); if (s == "in flight") return "in-flight"; if (s == "queued") return "queued"; if (s == "done") return "closed"; return "" }
  function dump(k,   l) {
    if (k == "" || (k in emitted)) return
    emitted[k] = 1
    while ((getline l < (w "/ins." k)) > 0) print l
    close(w "/ins." k)
  }
  BEGIN { cur = ""; pend = 0 }
  {
    if ($0 ~ /^#+ /) {
      dump(cur)
      for (i = 0; i < pend; i++) print ""
      pend = 0
      cur = ""
      if ($0 ~ /^## /) { h = substr($0, 4); sub(/[ \t]+$/, "", h); cur = slot(h); if (cur != "") seen[cur] = 1 }
      print
      next
    }
    if ($0 ~ /^[ \t]*$/) { if (cur != "") pend++; else print; next }
    for (i = 0; i < pend; i++) print ""
    pend = 0
    print
  }
  END {
    dump(cur)
    for (i = 0; i < pend; i++) print ""
    split("in-flight queued closed", order, " ")
    names["in-flight"] = "In flight"; names["queued"] = "Queued"; names["closed"] = "Done"
    for (j = 1; j <= 3; j++) {
      k = order[j]
      if (!(k in seen) && !(k in emitted)) {
        sz = 0; while ((getline l < (w "/ins." k)) > 0) sz++
        close(w "/ins." k)
        if (sz > 0) { print "## " names[k]; dump(k) }
      }
    }
  }
' "$MAIN_BACKLOG" > "$NEW_MAIN" || fail "could not build the merged list"

# Verify before replacing: every id the plan expects is in the merged list, once.
fm_shared_backlog_row_ids "$NEW_MAIN" | LC_ALL=C sort > "$WORK/new.ids"
if [ -n "$(LC_ALL=C uniq -d < "$WORK/new.ids")" ]; then
  fail "the merged list would carry a duplicate id; nothing was written"
fi
cut -f1 "$PLAN" | LC_ALL=C sort > "$WORK/plan.ids"
if ! cmp -s "$WORK/new.ids" "$WORK/plan.ids"; then
  fail "the merged list does not match the plan; nothing was written"
fi

# Owners first (an owner with no row is harmless), then the list, then the
# archive, and the mate lists last, so an interruption re-runs to the same result.
while IFS="$TABX" read -r action mate _seq _oldid newid _sec; do
  case "$action" in
    MOVE | RENAME | DUP) fm_shared_backlog_owner_set "$DATA" "$newid" "$mate" || fail "cannot record the owner of $newid" ;;
  esac
done < "$ACTIONS"
if ! cp "$NEW_MAIN" "$MAIN_BACKLOG.merge.tmp" || ! mv -f "$MAIN_BACKLOG.merge.tmp" "$MAIN_BACKLOG"; then
  fail "cannot write the merged list"
fi

for mate in $ARCHIVE_MATES; do
  home=$(secondmate_registry_field "$REG" "$mate" home)
  mate_archive="$home/data/done-archive.md"
  if [ -s "$MAIN_ARCHIVE" ]; then printf '\n' >> "$MAIN_ARCHIVE" || fail "cannot append the archive of $mate"; fi
  cat "$mate_archive" >> "$MAIN_ARCHIVE" || fail "cannot append the archive of $mate"
  : > "$mate_archive" || fail "cannot reset the archive of $mate"
done
for mate in $MATES; do
  home=$(secondmate_registry_field "$REG" "$mate" home)
  if ! printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md.merge.tmp" \
    || ! mv -f "$home/data/backlog.md.merge.tmp" "$home/data/backlog.md"; then
    fail "cannot reset the list of $mate"
  fi
done
echo "merged $MOVES task(s); mate lists are now empty and every read goes through the shared list"
