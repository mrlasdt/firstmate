#!/usr/bin/env bash
# Shared durable, supervisor-facing outcome publication for a confirmed merge.
#
# Both a merge performed by this home and a merge detected by its existing poll
# use this operation, so neither outcome depends on an agent remembering it.
# This operation publishes the poll's local actionable row; the watcher
# immediately delivers that row as observation handling, not a second outcome
# path.
#
# The destination is the home's role, never the caller's choice:
#   - a secondmate home reports upward on its parent channel, resolved and
#     appended through bin/fm-parent-channel-lib.sh under its channel contract;
#   - a main home reports to the captain through the durable wake queue.
# A poll observed in a secondmate home also receives a local durable wake after
# the upward write, so the mate can handle its own poll observation.
# A task's merge needs no new state file and no new transport. A merge without a
# task has no marker to keep and is recorded in the data ledger instead, as
# fm_merge_outcome_report_taskless below documents.
#
# Normal operation deduplicates the task's latest canonical PR identity through
# the merge-notification marker owned by bin/fm-pr-lib.sh. Main-home wake keys
# also include that PR identity so distinct PRs for a reused task remain
# distinct in queue presentation. The outcome is published before the marker
# is committed, so a failed commit stays eligible for at-least-once retry and
# may rarely duplicate rather than leave a merge silent.
#
# Sourced by bin/fm-pr-merge.sh, bin/fm-watch.sh, and tests. No side effects on
# source beyond its sourced libraries.

_FM_MERGE_OUTCOME_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-pr-lib.sh
. "$_FM_MERGE_OUTCOME_LIB_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-parent-channel-lib.sh
. "$_FM_MERGE_OUTCOME_LIB_DIR/fm-parent-channel-lib.sh"

# shellcheck disable=SC2034 # Public result consumed by sourcing callers.
FM_MERGE_OUTCOME_ALREADY_RECORDED=false

# fm_merge_outcome_report <home> <state> <task-id> <pr-url> <origin> [authority]
#
# <origin> says who observed the merge, because that decides whether the
# existing poll path also needs a local wake:
#   self - this home performed the merge.
#   poll - this home's merge poll detected the merge, so the canonical outcome
#          also wakes this home after any upward hop needed by a secondmate.
# Optional <authority> is away, attended, or external (the retired yolo and
# away-grant values are still accepted for a persisted authority written before
# the words model landed). Away, external, and the retired tags are appended to
# the ledger line; attended remains untagged. The merge entrypoint supplies its
# authority after forge acceptance, while the poll supplies the persisted
# identity-bound value or external when no matching record proves that this
# home authorized the merge.
#
# Returns 0 when the outcome is recorded (or already was), 2 on an invalid
# request, 3 when this home's own role or parent binding cannot be read well
# enough to say where the outcome belongs, and 1 on any other failure to
# record. A caller that has already merged must report a non-zero return rather
# than treat it as success: the merge landed and the record did not.
fm_merge_outcome_report() {  # <home> <state> <task-id> <pr-url> <origin> [authority]
  local home=$1 state=$2 id=$3 url=$4 origin=$5
  local authority=${6-} suffix=
  local self_rc=0 destination='' line lock status=0
  local provider host path number
  # shellcheck disable=SC2034 # Sourced wake helpers consume these scoped globals.
  local STATE FM_WAKE_QUEUE FM_WAKE_QUEUE_LOCK
  FM_MERGE_OUTCOME_ALREADY_RECORDED=false
  case "$origin" in self|poll) ;; *) return 2 ;; esac
  case "$authority" in
    away|external|yolo|away-grant) suffix=" $authority" ;;
    attended|'') ;;
    *) return 2 ;;
  esac
  fm_pr_task_id_valid "$id" || return 2
  fm_pr_url_parse "$url" || return 2
  provider=$FM_PR_PROVIDER
  host=$FM_PR_HOST
  path=$FM_PR_PATH
  number=$FM_PR_NUMBER
  [ -d "$state" ] && [ ! -L "$state" ] || return 1

  if destination=$(fm_parent_channel_destination "$home" "$state"); then
    line="done [key=merged-$id]: merged $id $FM_PR_URL$suffix"
  else
    self_rc=$?
    [ "$self_rc" -eq 1 ] || return 3
    destination=''
  fi

  STATE=$state
  # shellcheck source=bin/fm-wake-lib.sh
  . "$_FM_MERGE_OUTCOME_LIB_DIR/fm-wake-lib.sh"
  lock="$state/$id.pr-poll-merge-notified.lock"
  fm_lock_acquire_wait "$lock" || return 1
  if fm_pr_poll_merge_already_notified "$state" "$id" \
    "$provider" "$host" "$path" "$number"; then
    # shellcheck disable=SC2034 # Public result consumed by sourcing callers.
    FM_MERGE_OUTCOME_ALREADY_RECORDED=true
    fm_lock_release "$lock"
    return 0
  fi

  if [ -n "$destination" ]; then
    fm_parent_channel_append_once "$destination" "$(status_stamp_line "$line")" || status=1
  fi
  if [ "$status" -eq 0 ] && { [ "$origin" = poll ] || [ -z "$destination" ]; }; then
    fm_wake_append check "merged-$id-$FM_PR_URL" \
      "check: merge landed: $id $FM_PR_URL$suffix" || status=1
  fi
  if [ "$status" -eq 0 ]; then
    fm_pr_poll_merge_mark_notified "$state" "$id" \
      "$provider" "$host" "$path" "$number" || status=1
  fi
  fm_lock_release "$lock"
  # Opt-in fleet activity ledger (docs/fleet-ledger.md); off costs one file test.
  [ ! -e "${FM_CONFIG_OVERRIDE:-$home/config}/fleet-ledger" ] || [ "$status" -ne 0 ] || FM_HOME=$home FM_STATE_OVERRIDE=$state "$_FM_MERGE_OUTCOME_LIB_DIR/fm-fleet-ledger.sh" merged "$id" pr "$FM_PR_URL" || true
  return "$status"
}

# A merge without a task has no task record to read it back from, so its
# durable record is one line appended to <data>/taskless-merges.log:
#   <UTC time> <pr-url> project=<name> head=<sha> authority=<a> checks=<c>
# <authority> is away or attended, and <checks> is green or
# waived-no-local-ci-run: +local-ci waived the project's GitHub checks and no
# local CI run is known for that head. A waived line ends with
# basis=<who>+expected-head, what the merge rested on instead, where <who> is
# owner-word or standing-yolo (the project's registered +yolo). A green line
# merged on +yolo ends with basis=standing-yolo.
# A project name may hold spaces; every other field has none.
fm_merge_ledger_path() {  # <data>
  printf '%s/taskless-merges.log\n' "${1%/}"
}

# Whether that line can be appended, asked before the merge so a merge that
# could not be recorded is never started. Creates nothing.
fm_merge_ledger_writable() {  # <data>
  local ledger
  ledger=$(fm_merge_ledger_path "$1")
  if [ -e "$ledger" ] || [ -L "$ledger" ]; then
    [ -f "$ledger" ] && [ ! -L "$ledger" ] && [ -w "$ledger" ]
  else
    [ -d "$1" ] && [ -w "$1" ]
  fi
}

# Record and publish a confirmed merge that no task produced: the ledger line,
# then the same destination by home role as fm_merge_outcome_report. No
# notification marker is kept, because a merged pull request cannot be merged
# again. Returns 0, 1, 2, or 3 with that function's meanings.
fm_merge_outcome_report_taskless() {  # <home> <state> <data> <project> <pr-url> <head> <authority> <checks> <owner-word|standing-yolo>
  local home=$1 state=$2 data=$3 project=$4 url=$5 head=$6 authority=$7 checks=$8 who=$9
  local destination='' self_rc=0 key stamp suffix='' basis=''
  # shellcheck disable=SC2034 # Sourced wake helpers consume these scoped globals.
  local STATE FM_WAKE_QUEUE FM_WAKE_QUEUE_LOCK
  fm_pr_url_parse "$url" || return 2
  [ "$authority" != away ] || suffix=" away"
  stamp=$(date -u +%Y-%m-%dT%H:%M:%SZ) || return 1
  fm_merge_ledger_writable "$data" || return 1
  [ "$who" != standing-yolo ] || basis=" basis=$who"
  [ "$checks" = green ] || basis=" basis=$who+expected-head"
  printf '%s %s project=%s head=%s authority=%s checks=%s%s\n' \
    "$stamp" "$FM_PR_URL" "$project" "$head" "$authority" "$checks" "$basis" \
    >> "$(fm_merge_ledger_path "$data")" || return 1

  if destination=$(fm_parent_channel_destination "$home" "$state"); then
    key=$(printf '%s-%s' "${FM_PR_PATH##*/}" "$FM_PR_NUMBER" | tr -c 'A-Za-z0-9-' '-')
    fm_parent_channel_append_once "$destination" \
      "$(status_stamp_line "done [key=merged-$key]: merged without a task $FM_PR_URL$suffix")" || return 1
    return 0
  else
    self_rc=$?
    [ "$self_rc" -eq 1 ] || return 3
  fi
  STATE=$state
  # shellcheck source=bin/fm-wake-lib.sh
  . "$_FM_MERGE_OUTCOME_LIB_DIR/fm-wake-lib.sh"
  fm_wake_append check "merged-$FM_PR_URL" \
    "check: merged without a task: $project $FM_PR_URL$suffix" || return 1
}
