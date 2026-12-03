#!/usr/bin/env bash
# fm-tasks-axi.sh - run tasks-axi against THIS home's backlog from any working directory.
#
# Usage: fm-tasks-axi.sh [<tasks-axi command> [args...]]
#        fm-tasks-axi.sh --help
#
# Every routine firstmate backlog read or mutation goes through this command
# rather than a bare `tasks-axi`; `fm-tasks-axi.sh <command> --help` prints
# tasks-axi's own help. Arguments reach tasks-axi as given, apart from one
# rewrite that keeps file arguments meaning what the caller meant: a relative
# value of `--to` or any `--*-file` flag (`--body-file`, `--relation-file`, ...)
# is made absolute against the caller's working directory, because tasks-axi
# starts from the backlog root instead. `--report` stays as given: tasks-axi
# stores it verbatim as a link, which lifecycle transitions record relative to
# that same root.
#
# `show` (including `view`) and `list` decode stored captain-hold reasons
# through bin/fm-hold-reason-lib.sh, which owns the field-only decoding contract.
# Decoded reasons use quoted strings so embedded line breaks remain intact.
#
# Why it exists: a bare `tasks-axi` resolves the tracked `.tasks.toml` paths
# against its working directory, so from the code root it forks the queue
# whenever the home lives elsewhere; docs/configuration.md ("Backlog backend")
# owns that rationale.
#
# Addressing is bin/fm-backlog-transition-lib.sh's fm_backlog_tasks_axi_addressing,
# the same resolution the lifecycle transitions use: tasks-axi runs from the
# configured data directory's parent, so that home's own `.tasks.toml` (or
# tasks-axi's built-in defaults, which keep the archive beside the backlog)
# supplies the adapter, done_keep, and the archive path; a markdown backlog is
# additionally pinned to `<data>/backlog.md` through TASKS_AXI_FILE. The
# environment carries the pin rather than a trailing --file so the no-command
# dashboard works too. A configured non-markdown adapter is addressed by that
# root alone, so an inherited TASKS_AXI_FILE is cleared for it.
#
# The data directory is FM_DATA_OVERRIDE, else $FM_HOME/data, else the code
# root's data/ (FM_HOME unset keeps the single-home layout unchanged).
#
# Shared task store: a secondmate home with a local parent record has no backlog
# of its own. This command resolves its data directory to the primary home's
# (bin/fm-shared-backlog-lib.sh owns the mapping and the owner rule), lists and
# shows only the tasks that secondmate owns, refuses to change a task another
# owner holds (checking every id `mv` names), records the adding home as owner
# of the row `add` created (its real id, minted or given), and takes one write
# lock beside the shared file so concurrent writers serialize. The done archive
# is pruned per owner, so one owner's `done_keep` never evicts another's.
# `render`, `--file`, and every verb outside the read, add, task, mv, and prune
# set (such as `public-followup`) are refused in a secondmate home, as is a
# primary whose backend is not markdown. The primary home sees and changes
# every task.
#
# Refusals (exit 2, nothing run):
#   - tasks-axi missing from PATH;
#   - a caller-supplied --file, because this command owns the addressing and
#     tasks-axi would silently let the last --file win;
#   - `add` (or its `create` alias) with --start, so neither spelling places a
#     row In flight without the dispatch artifacts bin/fm-spawn.sh creates -
#     the task record, status file, and inbox that go with the row - which such
#     a row would lack, counting as live work nobody is doing that nothing
#     later would notice (`start <id>` stays a documented direct transition);
#   - a data directory that cannot be resolved, or whose backend configuration
#     cannot be read (bin/fm-tasks-axi-lib.sh owns that diagnostic);
#   - a markdown `<data>/backlog.md` that is itself a symlink, because the
#     first write would replace the link with a private copy, exactly the fork
#     this command exists to prevent. Lifecycle transitions refuse the same file.
# Otherwise the exit status is tasks-axi's own, unless decoding a read fails;
# in that case the decoder's nonzero status is returned.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
# shellcheck source=bin/fm-tasks-axi-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-hold-reason-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-hold-reason-lib.sh"

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

fail() {
  printf 'fm-tasks-axi: %s\n' "$*" >&2
  exit 2
}

case "${1:-}" in
  -h|--help)
    usage
    exit 0
    ;;
esac

CALLER_DIR=$(pwd)

absolute_from_caller() {  # <path-value>
  case "$1" in
    ''|-|/*) printf '%s' "$1" ;;
    *) printf '%s/%s' "$CALLER_DIR" "$1" ;;
  esac
}

ARGS=()
path_value_next=0
for arg in "$@"; do
  if [ "$path_value_next" = 1 ]; then
    ARGS+=("$(absolute_from_caller "$arg")")
    path_value_next=0
    continue
  fi
  case "$arg" in
    --file|--file=*)
      fail "this command always addresses this home's backlog at $DATA; drop --file, or run tasks-axi directly for another backlog"
      ;;
    --start)
      case "${1:-}" in
        add|create)
          fail "add --start would place a row In flight with no dispatch record; add it Queued and let bin/fm-spawn.sh start it"
          ;;
      esac
      ARGS+=("$arg")
      ;;
    --to|--*-file)
      ARGS+=("$arg")
      path_value_next=1
      ;;
    --to=*|--*-file=*)
      ARGS+=("${arg%%=*}=$(absolute_from_caller "${arg#*=}")")
      ;;
    *)
      ARGS+=("$arg")
      ;;
  esac
done

command -v tasks-axi >/dev/null 2>&1 || fail "tasks-axi is not on PATH; run bin/fm-bootstrap.sh for the install command"

FM_BACKLOG_TRANSITION_ERROR=
if ! fm_backlog_tasks_axi_addressing "$DATA"; then
  fail "${FM_BACKLOG_TRANSITION_ERROR:-data directory cannot be resolved: $DATA}"
fi

if [ -n "$FM_BACKLOG_AXI_FILE" ]; then
  if [ -L "$FM_BACKLOG_AXI_FILE" ]; then
    fail "$FM_BACKLOG_AXI_FILE is a symlink; a tasks-axi write would replace it with a regular file and fork the backlog - make it this home's real file"
  fi
  export TASKS_AXI_FILE="$FM_BACKLOG_AXI_FILE"
else
  unset TASKS_AXI_FILE
fi

# Shared task store (bin/fm-shared-backlog-lib.sh owns the contract): OWNER is
# the secondmate this home's tasks belong to, empty for the primary and for any
# home that keeps its own list; SHARED is the data directory that holds the list.
OWNER=$FM_BACKLOG_AXI_OWNER
SHARED=$FM_BACKLOG_AXI_DATA
VERB=${1:-}
VIEW='' READABLE=''
# shellcheck disable=SC2329 # Invoked by the EXIT trap below.
cleanup() {
  [ -z "$VIEW" ] || rm -f "$VIEW"
  [ -z "$READABLE" ] || rm -f "$READABLE"
  fm_shared_backlog_lock_release
}
trap 'cleanup' EXIT
trap 'exit 143' TERM
trap 'exit 130' INT HUP

cd "$FM_BACKLOG_AXI_ROOT" || fail "cannot enter the backlog root $FM_BACKLOG_AXI_ROOT"

KIND=$(fm_shared_backlog_verb_class "$VERB")
# The ids whose owner this command checks and updates: the one task a task verb
# names first, or every id `mv` names.
task_id=${2:-}
TASK_IDS=()
case "$KIND" in
  task)
    case "$task_id" in ''|-*) ;; *) TASK_IDS=("$task_id") ;; esac
    ;;
  move)
    skip_next=0
    for arg in ${ARGS[@]+"${ARGS[@]:1}"}; do
      if [ "$skip_next" = 1 ]; then
        skip_next=0
        continue
      fi
      case "$arg" in
        --to) skip_next=1 ;;
        -*) ;;
        *) TASK_IDS+=("$arg") ;;
      esac
    done
    ;;
esac
case "$KIND" in
  read)
    if [ -n "$OWNER" ]; then
      case "$VERB" in show|view|list) scope=readable ;; *) scope=mine ;; esac
      VIEW=$(fm_shared_backlog_make_view "$SHARED" "$OWNER" "$scope") || fail "cannot build the owner view of the shared backlog"
      export TASKS_AXI_FILE="$VIEW"
    fi
    case "$VERB" in
      show|view|list)
        set -o pipefail
        tasks-axi ${ARGS[@]+"${ARGS[@]}"} | fm_hold_reason_decode_stream
        exit $?
        ;;
      '')
        if [ -n "$OWNER" ]; then
          # The dashboard counts readiness over the `mine` view and names each
          # row's real blockers from the readable one.
          READABLE=$(fm_shared_backlog_make_view "$SHARED" "$OWNER" readable) || fail "cannot build the owner view of the shared backlog"
          set -o pipefail
          tasks-axi ${ARGS[@]+"${ARGS[@]}"} | fm_shared_backlog_real_blockers "$READABLE"
          exit $?
        fi
        ;;
    esac
    tasks-axi ${ARGS[@]+"${ARGS[@]}"}
    exit $?
    ;;
  render|other)
    [ -z "$OWNER" ] || fail "${VERB} acts on the whole shared list; run it from the primary home"
    ;;
  task|move)
    if [ -n "$OWNER" ] && [ "${#TASK_IDS[@]}" -eq 0 ]; then
      fail "name the task id first so its owner can be checked against $OWNER"
    fi
    ;;
esac

if [ -z "$FM_BACKLOG_AXI_FILE" ]; then
  exec tasks-axi ${ARGS[@]+"${ARGS[@]}"}
fi

fm_shared_backlog_lock_acquire "$SHARED" || fail "${FM_BACKLOG_TRANSITION_ERROR:-the shared backlog is locked}"
if [ -n "$OWNER" ]; then
  for id in ${TASK_IDS[@]+"${TASK_IDS[@]}"}; do
    if [ "$(fm_shared_backlog_owner_of "$SHARED" "$id")" != "$OWNER" ]; then
      fail "task $id is not owned by $OWNER in the shared backlog"
    fi
  done
fi

row_ids_of_list() {
  [ ! -f "$FM_BACKLOG_AXI_FILE" ] || fm_shared_backlog_row_ids "$FM_BACKLOG_AXI_FILE" | sort
}

status=0
case "$KIND" in
  add)
    ids_before=$(row_ids_of_list)
    tasks-axi ${ARGS[@]+"${ARGS[@]}"}
    status=$?
    if [ "$status" -eq 0 ]; then
      added=$(comm -13 <(printf '%s\n' "$ids_before") <(row_ids_of_list))
      for id in $added; do
        if ! fm_shared_backlog_owner_set "$SHARED" "$id" "${OWNER:-main}"; then
          tasks-axi rm "$id" --file "$FM_BACKLOG_AXI_FILE" >/dev/null 2>&1 || true
          printf 'fm-tasks-axi: could not record the owner of %s; the add was rolled back\n' "$id" >&2
          status=1
        fi
      done
    fi
    ;;
  prune|task)
    keep=''
    run_args=()
    skip_next=0
    prune_state="done"
    prev=''
    for arg in ${ARGS[@]+"${ARGS[@]}"}; do
      if [ "$skip_next" = 1 ]; then
        skip_next=0
        keep=$arg
        continue
      fi
      case "$arg" in
        --keep) skip_next=1; continue ;;
        --keep=*) keep=${arg#--keep=}; continue ;;
      esac
      [ "$prev" != --state ] || prune_state=$arg
      case "$arg" in --state=*) prune_state=${arg#--state=} ;; esac
      prev=$arg
      run_args+=("$arg")
    done
    scoped=0
    case "$VERB" in
      prune) fm_shared_backlog_has_owners "$SHARED" && scoped=1 ;;
      done|close)
        case " ${run_args[*]} " in *" --no-prune "*) ;; *) fm_shared_backlog_has_owners "$SHARED" && scoped=1 ;; esac
        ;;
    esac
    if [ "$scoped" = 1 ] && [ "$VERB" = prune ]; then
      # tasks-axi would prune the whole list; keep the count per owner instead.
      if ! fm_shared_backlog_prune_owner "$SHARED" "$FM_BACKLOG_AXI_ROOT" "${OWNER:-main}" "$prune_state" "$keep"; then
        printf 'fm-tasks-axi: %s\n' "${FM_BACKLOG_TRANSITION_ERROR:-prune failed}" >&2
        status=1
      fi
    elif [ "$scoped" = 1 ]; then
      tasks-axi "${run_args[@]}" --no-prune
      status=$?
      if [ "$status" -eq 0 ]; then
        if ! fm_shared_backlog_prune_owner "$SHARED" "$FM_BACKLOG_AXI_ROOT" "${OWNER:-main}" "done" "$keep"; then
          printf 'fm-tasks-axi: %s\n' "${FM_BACKLOG_TRANSITION_ERROR:-prune failed}" >&2
          status=1
        fi
      fi
    else
      [ -z "$keep" ] || run_args+=(--keep "$keep")
      tasks-axi "${run_args[@]}"
      status=$?
    fi
    if [ "$status" -eq 0 ] && { [ "$VERB" = rm ] || [ "$VERB" = delete ]; }; then
      fm_shared_backlog_owner_set "$SHARED" "$task_id" main || true
    fi
    ;;
  *)
    tasks-axi ${ARGS[@]+"${ARGS[@]}"}
    status=$?
    if [ "$status" -eq 0 ] && [ "$KIND" = move ]; then
      # The rows left this list, so their owner entries go with them.
      for id in ${TASK_IDS[@]+"${TASK_IDS[@]}"}; do
        fm_shared_backlog_owner_set "$SHARED" "$id" main || true
      done
    fi
    ;;
esac
exit "$status"
