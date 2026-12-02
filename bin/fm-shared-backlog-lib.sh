# shellcheck shell=bash disable=SC2034 # Output globals are read by the sourcing callers.
# Shared task store: one backlog for the primary home and every local secondmate.
#
# A secondmate home whose .fm-secondmate-parent record is a local route has no
# backlog of its own. Every backlog read and write it makes lands in its parent
# home's data/ (the primary, following a chain of nested mates to the top), and
# the mate sees only the tasks it owns, plus, read-only, the tasks they are
# blocked by. The primary sees every task.
#
# Owner rule (the one rule; the fleet pane's --filter reads the same file):
#   - the owner of a task is recorded in <primary data>/backlog-owners.tsv,
#     one "<id><TAB><owner>" line per task, where <owner> is a secondmate id;
#   - a task with no line is owned by main;
#   - `add` records the owner of the home that adds the task.
# fm_shared_backlog_owner_of is the single reader of that rule.
#
# A remote-route mate cannot share a local file and keeps its own backlog, as
# does a legacy mate home that has no parent record; both resolve to an empty
# owner and an unchanged data directory. A present but unreadable parent record
# is an error, never a silent fork of the list.
#
# Writes are serialized through one lock directory beside the shared file
# (<primary data>/.backlog.lock). The lock is reentrant inside one shell through
# FM_SHARED_BACKLOG_LOCK_DEPTH, which is deliberately never exported: an exec'd
# child firstmate script must take the lock itself, so a caller must not hold it
# across such a child.
#
# docs/configuration.md ("Shared task store") owns the operator-facing contract.

FM_SHARED_BACKLOG_LIB_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)"
# shellcheck source=bin/fm-primary-scope-lib.sh disable=SC1091
. "$FM_SHARED_BACKLOG_LIB_DIR/fm-primary-scope-lib.sh"
# shellcheck source=bin/fm-secondmate-parent-lib.sh disable=SC1091
. "$FM_SHARED_BACKLOG_LIB_DIR/fm-secondmate-parent-lib.sh"

export -n FM_SHARED_BACKLOG_LOCK_DEPTH 2>/dev/null || true
FM_SHARED_BACKLOG_LOCK_DEPTH=${FM_SHARED_BACKLOG_LOCK_DEPTH:-0}
FM_SHARED_BACKLOG_LOCK_WAIT=${FM_SHARED_BACKLOG_LOCK_WAIT:-120}
FM_SHARED_BACKLOG_OWNERS_NAME=backlog-owners.tsv

FM_SHARED_BACKLOG_DATA=
FM_SHARED_BACKLOG_OWNER=
FM_SHARED_BACKLOG_HELD_LOCK=

# The id a secondmate home carries in its marker, empty for any other home.
fm_shared_backlog_mate_id() {  # <home>
  local id
  fm_root_is_secondmate_home "$1" || return 1
  IFS= read -r id < "$1/.fm-secondmate-home" || true
  id=${id//[[:space:]]/}
  printf '%s\n' "$id"
}

# Resolve <data-dir> to the data directory that holds its tasks.
# Sets FM_SHARED_BACKLOG_DATA (the directory the caller must use) and
# FM_SHARED_BACKLOG_OWNER (the owner filter: a secondmate id, or empty for an
# unfiltered view). An ordinary home resolves to itself with no owner. Returns 2
# with FM_BACKLOG_TRANSITION_ERROR set on a record that cannot be trusted.
fm_shared_backlog_resolve() {  # <data-dir>
  local data=$1 home hops=0 mate_id='' next
  FM_SHARED_BACKLOG_DATA=$data
  FM_SHARED_BACKLOG_OWNER=
  while [ "$hops" -lt 8 ]; do
    hops=$((hops + 1))
    case "$data" in
      */data|*/data/) ;;
      *) return 0 ;;
    esac
    home=${data%/}
    home=${home%/data}
    [ -n "$home" ] || return 0
    fm_root_is_secondmate_home "$home" || return 0
    if [ -z "$mate_id" ]; then
      mate_id=$(fm_shared_backlog_mate_id "$home") || return 0
    fi
    if [ ! -e "$home/.fm-secondmate-parent" ] && [ ! -L "$home/.fm-secondmate-parent" ]; then
      # A legacy mate home predating the parent record keeps its own list.
      return 0
    fi
    if ! fm_secondmate_parent_record_parse "$home/.fm-secondmate-parent"; then
      FM_BACKLOG_TRANSITION_ERROR="secondmate parent record at $home/.fm-secondmate-parent is unreadable; refusing to guess which backlog this home shares"
      return 2
    fi
    [ "$FM_SECONDMATE_PARENT_ROUTE" = local ] || return 0
    next=$FM_SECONDMATE_PARENT_HOME/data
    if [ ! -d "$next" ]; then
      FM_BACKLOG_TRANSITION_ERROR="the shared backlog directory $next of secondmate $mate_id does not exist"
      return 2
    fi
    data=$next
    FM_SHARED_BACKLOG_DATA=$data
    FM_SHARED_BACKLOG_OWNER=$mate_id
  done
  FM_BACKLOG_TRANSITION_ERROR="secondmate parent chain from $1 is too deep or loops"
  return 2
}

# Print the effective data directory for <data-dir> (the mapping alone).
fm_shared_backlog_map() {  # <data-dir>
  fm_shared_backlog_resolve "$1" || return $?
  printf '%s\n' "$FM_SHARED_BACKLOG_DATA"
}

fm_shared_backlog_owners_file() {  # <effective-data-dir>
  printf '%s/%s\n' "${1%/}" "$FM_SHARED_BACKLOG_OWNERS_NAME"
}

# True when the shared list has any secondmate-owned task recorded.
fm_shared_backlog_has_owners() {  # <effective-data-dir>
  [ -s "$(fm_shared_backlog_owners_file "$1")" ]
}

# The one owner reader: prints the owner of <id> ("main" when unrecorded).
fm_shared_backlog_owner_of() {  # <effective-data-dir> <id>
  local owners owner=''
  owners=$(fm_shared_backlog_owners_file "$1")
  if [ -f "$owners" ]; then
    owner=$(awk -F '\t' -v id="$2" '$1 == id { v = $2 } END { if (v != "") print v }' "$owners")
  fi
  printf '%s\n' "${owner:-main}"
}

# Record <owner> for <id> ("main" removes the entry). Caller holds the lock.
fm_shared_backlog_owner_set() {  # <effective-data-dir> <id> <owner>
  local owners tmp
  owners=$(fm_shared_backlog_owners_file "$1")
  if [ ! -f "$owners" ] && [ "$3" = main ]; then
    return 0
  fi
  tmp=$(mktemp "${owners}.XXXXXX") || return 1
  if [ -f "$owners" ]; then
    awk -F '\t' -v id="$2" '$1 != id' "$owners" > "$tmp" || { rm -f "$tmp"; return 1; }
  fi
  if [ "$3" != main ]; then
    printf '%s\t%s\n' "$2" "$3" >> "$tmp" || { rm -f "$tmp"; return 1; }
  fi
  chmod 600 "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$owners"
}

# Awk helpers shared by the readers below: rowid() names the task a line opens,
# blockers() lists the ids in a row's trailing blocked-by tokens, and BEGIN loads
# the owners file (awk variable `owners`) into own[].
FM_SHARED_BACKLOG_AWK_ROWS='
  function rowid(s,   t) {
    if (match(s, /^- \[[ xX]\] [^ ]+ - /)) {
      t = substr(s, 1, RLENGTH); sub(/^- \[[ xX]\] /, "", t); sub(/ - $/, "", t); return t
    }
    if (match(s, /^- \*\*[^*]+\*\* - /)) {
      t = substr(s, 1, RLENGTH); sub(/^- \*\*/, "", t); sub(/\*\* - $/, "", t); return t
    }
    return ""
  }
  function blockers(s,   out) {
    out = ""
    while (match(s, / \([^()]*\)$/)) s = substr(s, 1, RSTART - 1)
    while (match(s, / blocked-by: [^ ]+$/)) {
      out = out " " substr(s, RSTART + 13)
      s = substr(s, 1, RSTART - 1)
    }
    return out
  }
  BEGIN {
    FS = "\001"
    while ((getline line < owners) > 0) {
      n = index(line, "\t")
      if (n > 0) own[substr(line, 1, n - 1)] = substr(line, n + 1)
    }
  }
'

# Build in <out> the view of <backlog> an owner may see: headings and free text
# stay, and a task row (with its indented body) stays when <owner> owns it. The
# default `readable` scope also keeps every row another owner holds that a kept
# row is blocked by, directly or through other blockers, so blocked work never
# reads as ready; writes to those rows are still refused by the owner check.
# The `owned` scope keeps only <owner>'s own rows. The `mine` scope keeps the
# same rows for tasks-axi, which reads a blocker missing from its file as
# resolved: an open row blocked by an open row of another owner also names
# itself as a blocker there, so it still reads as blocked and never as ready.
# That stand-in is for tasks-axi's counting only; fm_shared_backlog_real_blockers
# (tasks-axi listings) and fm_shared_backlog_drop_standins (title-line listings)
# keep it out of any listing a person reads.
fm_shared_backlog_view() {  # <backlog> <owners-file> <owner> <out> [readable|owned|mine]
  local owners=$2
  [ -f "$owners" ] || owners=/dev/null
  if [ ! -f "$1" ]; then
    : > "$4"
    return 0
  fi
  awk -v owner="$3" -v owners="$owners" -v scope="${5:-readable}" "$FM_SHARED_BACKLOG_AWK_ROWS"'
    function selfblocked(s, id,   t) {
      t = ""
      while (match(s, / \([^()]*\)$/)) { t = substr(s, RSTART) t; s = substr(s, 1, RSTART - 1) }
      return s " blocked-by: " id t
    }
    NR == FNR {
      if ($0 ~ /^## /) { done = ($0 ~ /^## +Done[ \t]*$/); next }
      id = rowid($0)
      if (id != "") {
        rows[id] = 1
        if (!done && $0 !~ /^- \[[xX]\] /) open[id] = 1
        by[id] = blockers($0)
        if (((id in own) ? own[id] : "main") == owner) { kept[id] = 1; todo[++ntodo] = id }
      }
      next
    }
    FNR == 1 && scope == "readable" {
      for (i = 1; i <= ntodo; i++) {
        n = split(by[todo[i]], ids, " ")
        for (j = 1; j <= n; j++) {
          if ((ids[j] in rows) && !(ids[j] in kept)) { kept[ids[j]] = 1; todo[++ntodo] = ids[j] }
        }
      }
    }
    FNR == 1 { keep = 1; inrow = 0 }
    {
      line = $0
      if (line ~ /^#/) { inrow = 0; keep = 1; print line; next }
      id = rowid(line)
      if (id != "") {
        inrow = 1
        keep = (id in kept)
        if (keep && scope == "mine" && (id in open)) {
          n = split(by[id], ids, " ")
          for (j = 1; j <= n; j++) if ((ids[j] in open) && !(ids[j] in kept)) { line = selfblocked(line, id); break }
        }
        if (keep) print line
        next
      }
      if (line == "") { print line; next }
      if (inrow && line ~ /^[ \t]/) { if (keep) print line; next }
      inrow = 0; keep = 1; print line
    }
  ' "$1" "$1" > "$4"
}

# Check the connected set a handoff of <id>... to <owner> moves: the open tasks
# linked to <id>... by blocked-by edges in either direction, followed through
# main's open tasks. Prints `stray <id>` for each main task the handoff would
# strand (none means the named ids carry the set), and `link <text>` for each
# edge to a task another secondmate already owns, which stays as it is.
# Done rows block nothing and are not followed.
fm_shared_backlog_handoff_set() {  # <effective-data-dir> <owner> <id>...
  local data=${1%/} owner=$2 owners
  shift 2
  [ -f "$data/backlog.md" ] || return 0
  owners=$(fm_shared_backlog_owners_file "$data")
  [ -f "$owners" ] || owners=/dev/null
  awk -v owner="$owner" -v owners="$owners" -v named="$*" "$FM_SHARED_BACKLOG_AWK_ROWS"'
    /^## / { done = ($0 ~ /^## +Done[ \t]*$/); next }
    {
      id = rowid($0)
      if (id == "" || done || $0 ~ /^- \[[xX]\] /) next
      open[id] = 1
      n = split(blockers($0), ids, " ")
      for (j = 1; j <= n; j++) { nb[id] = nb[id] " " ids[j]; nb[ids[j]] = nb[ids[j]] " " id; blk[id, ids[j]] = 1 }
    }
    END {
      n = split(named, todo, " ")
      for (i = 1; i <= n; i++) seen[todo[i]] = 1
      for (i = 1; i <= n; i++) {
        x = todo[i]
        m = split(nb[x], ids, " ")
        for (j = 1; j <= m; j++) {
          o = ids[j]
          if (!(o in open) || ((x, o) in told)) continue
          told[x, o] = 1
          w = (o in own) ? own[o] : "main"
          if (w == owner) continue
          if (w != "main") {
            if ((o, x) in blk) print "link " o " (owner " w ") blocked-by " x
            if ((x, o) in blk) print "link " x " blocked-by " o " (owner " w ")"
            continue
          }
          if (o in seen) continue
          seen[o] = 1; todo[++n] = o; print "stray " o
        }
      }
    }
  ' "$data/backlog.md"
}

# Direct readers of backlog.md (digests, snapshots) call this once and read
# FM_SHARED_BACKLOG_READ_PATH: the home's own file unchanged for a primary or a
# home that keeps its own list, or a temporary view of a shared mate's own rows
# (the `owned` scope, `mine` for a reader that runs tasks-axi on it, or
# `readable` for a reader that resolves blockers itself and then keeps only the
# mate's own rows), so no other owner's task counts as the mate's work.
# fm_shared_backlog_read_done removes any temporary view. Returns 2 on a record
# that cannot be trusted, with FM_BACKLOG_TRANSITION_ERROR set.
FM_SHARED_BACKLOG_READ_PATH=
FM_SHARED_BACKLOG_READ_TMP=
fm_shared_backlog_read_open() {  # <data-dir> [owned|mine|readable]
  local rc=0 scope=${2:-owned}
  FM_SHARED_BACKLOG_READ_PATH=${1%/}/backlog.md
  FM_SHARED_BACKLOG_READ_TMP=
  fm_shared_backlog_resolve "$1" || rc=$?
  [ "$rc" -eq 0 ] || return "$rc"
  FM_SHARED_BACKLOG_READ_PATH=${FM_SHARED_BACKLOG_DATA%/}/backlog.md
  [ -n "$FM_SHARED_BACKLOG_OWNER" ] || return 0
  FM_SHARED_BACKLOG_READ_TMP=$(fm_shared_backlog_make_view "$FM_SHARED_BACKLOG_DATA" "$FM_SHARED_BACKLOG_OWNER" "$scope") || {
    FM_SHARED_BACKLOG_READ_TMP=
    FM_BACKLOG_TRANSITION_ERROR="cannot build the owner view of the shared backlog"
    return 2
  }
  FM_SHARED_BACKLOG_READ_PATH=$FM_SHARED_BACKLOG_READ_TMP
}

fm_shared_backlog_read_done() {
  [ -z "$FM_SHARED_BACKLOG_READ_TMP" ] || rm -f "$FM_SHARED_BACKLOG_READ_TMP"
  FM_SHARED_BACKLOG_READ_TMP=
}

# Print the path of a temporary file holding <owner>'s view of the shared list
# in [scope] (see fm_shared_backlog_view); the caller removes it.
fm_shared_backlog_make_view() {  # <effective-data-dir> <owner> [readable|owned|mine]
  local tmp
  tmp=$(mktemp "${TMPDIR:-/tmp}/fm-backlog-view.XXXXXX") || return 1
  if ! fm_shared_backlog_view "${1%/}/backlog.md" "$(fm_shared_backlog_owners_file "$1")" "$2" "$tmp" "${3:-readable}"; then
    rm -f "$tmp"
    return 1
  fi
  printf '%s\n' "$tmp"
}

# Filter tasks-axi output (stdin to stdout) read from a `mine` view so its rows
# name their real blockers: in every table with `id` and `blocked_by` columns, a
# row whose blocked_by names the row itself (the `mine` stand-in) gets the
# blocked_by that tasks-axi reports for that row over <readable-view>, which
# holds the other owners' blocker rows. Every other byte passes unchanged, so
# the row set, counts, and readiness stay the `mine` view's own.
fm_shared_backlog_real_blockers() {  # <readable-view>
  local real
  real=$(tasks-axi list --file "$1" --fields blocked_by) || return 1
  FM_SHARED_BACKLOG_REAL="$real" awk '
    function cells(s, out,   n, i, c, q, cur) {
      n = 0; cur = ""; q = 0
      for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (q) {
          cur = cur c
          if (c == "\\") { i++; cur = cur substr(s, i, 1) } else if (c == "\"") q = 0
          continue
        }
        if (c == ",") { out[++n] = cur; cur = ""; continue }
        if (c == "\"") q = 1
        cur = cur c
      }
      out[++n] = cur
      return n
    }
    function unquote(s) {
      if (s ~ /^".*"$/) { s = substr(s, 2, length(s) - 2); gsub(/\\"/, "\"", s); gsub(/\\\\/, "\\", s) }
      return s
    }
    # header(line): set indent, idcol and bycol for a TOON table header line.
    function header(s,   f, n, i, fields) {
      if (!match(s, /^ *[A-Za-z_]+\[[0-9]+\]\{[^}]*\}:$/)) return 0
      match(s, /^ */); indent = RLENGTH
      f = s; sub(/^[^{]*\{/, "", f); sub(/\}:$/, "", f)
      n = split(f, fields, ","); idcol = 0; bycol = 0
      for (i = 1; i <= n; i++) { if (fields[i] == "id") idcol = i; if (fields[i] == "blocked_by") bycol = i }
      return 1
    }
    BEGIN {
      n = split(ENVIRON["FM_SHARED_BACKLOG_REAL"], lines, "\n")
      for (k = 1; k <= n; k++) {
        if (header(lines[k])) { tab = (idcol && bycol); continue }
        if (!tab) continue
        match(lines[k], /^ */)
        if (RLENGTH <= indent) { tab = 0; continue }
        c = cells(substr(lines[k], RLENGTH + 1), row)
        real[unquote(row[idcol])] = row[bycol]
      }
      tab = 0
    }
    header($0) { tab = (idcol && bycol); print; next }
    tab {
      match($0, /^ */)
      if (RLENGTH <= indent) { tab = 0; print; next }
      lead = substr($0, 1, RLENGTH)
      c = cells(substr($0, RLENGTH + 1), row)
      id = unquote(row[idcol])
      self = 0
      m = split(unquote(row[bycol]), by, ",")
      for (j = 1; j <= m; j++) if (by[j] == id) self = 1
      if (!self || !(id in real)) { print; next }
      row[bycol] = real[id]
      out = row[1]
      for (j = 2; j <= c; j++) out = out "," row[j]
      print lead out
      next
    }
    { print }
  '
}

# Print <mine-view> with each row's self-naming stand-in blocker removed, so a
# reader that renders its title lines directly names only the real blockers.
fm_shared_backlog_drop_standins() {  # <mine-view>
  awk -v owners=/dev/null "$FM_SHARED_BACKLOG_AWK_ROWS"'
    {
      id = rowid($0)
      if (id == "") { print; next }
      s = $0; t = ""
      while (match(s, / \([^()]*\)$/)) { t = substr(s, RSTART) t; s = substr(s, 1, RSTART - 1) }
      tok = " blocked-by: " id
      if (length(s) > length(tok) && substr(s, length(s) - length(tok) + 1) == tok) s = substr(s, 1, length(s) - length(tok))
      print s t
    }
  ' "$1"
}

# Print every task id in <backlog> one per line.
fm_shared_backlog_row_ids() {  # <backlog>
  awk '
    /^## / { s = $0; next }
    {
      if (match($0, /^- \[[ xX]\] [^ ]+ - /)) { t = substr($0, 1, RLENGTH); sub(/^- \[[ xX]\] /, "", t); sub(/ - $/, "", t); print t; next }
      if (match($0, /^- \*\*[^*]+\*\* - /)) { t = substr($0, 1, RLENGTH); sub(/^- \*\*/, "", t); sub(/\*\* - $/, "", t); print t }
    }
  ' "$1"
}

fm_shared_backlog_lock_path() {  # <effective-data-dir>
  printf '%s/.backlog.lock\n' "${1%/}"
}

_fm_shared_backlog_require_lock() {
  command -v fm_lock_acquire_wait_max >/dev/null 2>&1 && return 0
  # shellcheck source=bin/fm-wake-lib.sh disable=SC1091
  . "$FM_SHARED_BACKLOG_LIB_DIR/fm-wake-lib.sh"
}

# Take the shared write lock (reentrant in this shell). Release with
# fm_shared_backlog_lock_release in the same shell.
fm_shared_backlog_lock_acquire() {  # <effective-data-dir>
  local lock
  if [ "$FM_SHARED_BACKLOG_LOCK_DEPTH" -gt 0 ]; then
    FM_SHARED_BACKLOG_LOCK_DEPTH=$((FM_SHARED_BACKLOG_LOCK_DEPTH + 1))
    return 0
  fi
  _fm_shared_backlog_require_lock
  lock=$(fm_shared_backlog_lock_path "$1")
  if ! fm_lock_acquire_wait_max "$lock" "$FM_SHARED_BACKLOG_LOCK_WAIT"; then
    FM_BACKLOG_TRANSITION_ERROR="the shared backlog is locked by another writer ($lock); retry"
    return 1
  fi
  FM_SHARED_BACKLOG_HELD_LOCK=$lock
  FM_SHARED_BACKLOG_LOCK_DEPTH=1
  _fm_shared_backlog_sweep_strays "$lock"
}

# A contender that loses the lock race can leave its owner link inside the
# winner's owner directory after the winner has already released, which keeps
# that directory from ever being removed. A real owner or staging directory
# holds files and never a symlink, so a directory of only symlinks is a leak.
# The caller holds the lock, so no live owner directory can match.
_fm_shared_backlog_sweep_strays() {  # <lock>
  local dir entry live
  live=$(readlink "$1" 2>/dev/null || true)
  for dir in "$1".owner.*; do
    [ -d "$dir" ] && [ ! -L "$dir" ] || continue
    [ "$dir" != "$live" ] || continue
    for entry in "$dir"/* "$dir"/.[!.]*; do
      [ -e "$entry" ] || [ -L "$entry" ] || continue
      [ -L "$entry" ] || continue 2
      rm -f "$entry" 2>/dev/null || true
    done
    rmdir "$dir" 2>/dev/null || true
  done
}

fm_shared_backlog_lock_release() {
  [ "$FM_SHARED_BACKLOG_LOCK_DEPTH" -gt 0 ] || return 0
  FM_SHARED_BACKLOG_LOCK_DEPTH=$((FM_SHARED_BACKLOG_LOCK_DEPTH - 1))
  if [ "$FM_SHARED_BACKLOG_LOCK_DEPTH" -eq 0 ]; then
    fm_lock_release "$FM_SHARED_BACKLOG_HELD_LOCK"
    FM_SHARED_BACKLOG_HELD_LOCK=
  fi
}

# Verbs that name one task as their first positional argument.
fm_shared_backlog_verb_class() {  # <verb>
  case "$1" in
    show|view|list|ready|'') printf 'read\n' ;;
    add|create) printf 'add\n' ;;
    start|done|close|reopen|update|edit|rm|delete|block|unblock|hold|unhold) printf 'task\n' ;;
    mv) printf 'move\n' ;;
    prune) printf 'prune\n' ;;
    render) printf 'render\n' ;;
    *) printf 'other\n' ;;
  esac
}

# Prune one owner's rows of <state> through tasks-axi itself, so its keep and
# public-followup rules apply unchanged, while other owners' rows stay out of
# the count. Caller holds the lock. [keep] defaults to the root's done_keep.
fm_shared_backlog_prune_owner() {  # <effective-data-dir> <root> <owner> <state> [keep]
  local data=${1%/} root=$2 owner=$3 state=$4 keep=${5:-} file owners tmpdir sum_before sum_after
  local -a keep_args=()
  file=$data/backlog.md
  [ -f "$file" ] || return 0
  owners=$(fm_shared_backlog_owners_file "$data")
  tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/fm-backlog-prune.XXXXXX") || return 1
  [ -z "$keep" ] || keep_args=(--keep "$keep")
  sum_before=$(cksum < "$file")
  fm_shared_backlog_view "$file" "$owners" "$owner" "$tmpdir/view.md" owned
  fm_shared_backlog_row_ids "$tmpdir/view.md" | sort > "$tmpdir/before.ids"
  if ! (cd "$root" && TASKS_AXI_FILE="$tmpdir/view.md" tasks-axi prune --state "$state" "${keep_args[@]+"${keep_args[@]}"}") > "$tmpdir/prune.out" 2>&1; then
    FM_BACKLOG_TRANSITION_ERROR=$(sed -n '1p' "$tmpdir/prune.out")
    rm -rf "$tmpdir"
    return 1
  fi
  fm_shared_backlog_row_ids "$tmpdir/view.md" | sort > "$tmpdir/after.ids"
  comm -23 "$tmpdir/before.ids" "$tmpdir/after.ids" > "$tmpdir/removed.ids"
  if [ ! -s "$tmpdir/removed.ids" ]; then
    rm -rf "$tmpdir"
    return 0
  fi
  sum_after=$(cksum < "$file")
  if [ "$sum_before" != "$sum_after" ]; then
    FM_BACKLOG_TRANSITION_ERROR="the shared backlog changed while pruning; retry"
    rm -rf "$tmpdir"
    return 1
  fi
  # The configured archive already received the rows; a root with no archive
  # setting made tasks-axi write beside the temporary view, so move that block
  # to the default archive beside the real backlog.
  if [ -f "$tmpdir/done-archive.md" ]; then
    cat "$tmpdir/done-archive.md" >> "$data/done-archive.md" || {
      FM_BACKLOG_TRANSITION_ERROR="cannot append to $data/done-archive.md"
      rm -rf "$tmpdir"
      return 1
    }
  fi
  cp -p "$file" "$tmpdir/new.md" || { rm -rf "$tmpdir"; return 1; }
  awk -v ids="$tmpdir/removed.ids" '
    function rowid(s,   t) {
      if (match(s, /^- \[[ xX]\] [^ ]+ - /)) { t = substr(s, 1, RLENGTH); sub(/^- \[[ xX]\] /, "", t); sub(/ - $/, "", t); return t }
      if (match(s, /^- \*\*[^*]+\*\* - /)) { t = substr(s, 1, RLENGTH); sub(/^- \*\*/, "", t); sub(/\*\* - $/, "", t); return t }
      return ""
    }
    BEGIN { FS = "\001"; while ((getline l < ids) > 0) gone[l] = 1; drop = 0; held = 0 }
    {
      if (drop && $0 == "") { held++; next }
      if (drop && $0 ~ /^[ \t]/) { held = 0; next }
      for (; held > 0; held--) print ""
      if ($0 ~ /^#/) { drop = 0; print; next }
      id = rowid($0)
      if (id != "") { drop = (id in gone); if (!drop) print; next }
      drop = 0
      print
    }
    END { for (; held > 0; held--) print "" }
  ' "$file" > "$tmpdir/new.md" || { rm -rf "$tmpdir"; return 1; }
  if ! mv -f "$tmpdir/new.md" "$file"; then
    FM_BACKLOG_TRANSITION_ERROR="cannot rewrite $file after archiving"
    rm -rf "$tmpdir"
    return 1
  fi
  while IFS= read -r removed; do
    fm_shared_backlog_owner_set "$data" "$removed" main || true
  done < "$tmpdir/removed.ids"
  rm -rf "$tmpdir"
}
