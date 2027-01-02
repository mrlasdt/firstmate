#!/usr/bin/env bash
# fm-bearings-board.sh - build and arm the /bearings lavish fleet board.
#
# The board is the captain-facing interactive surface of /bearings lavish: the
# shipped template (.agents/skills/bearings/assets/board-template.html) plus one
# injected fm-bearings-board.v1 JSON payload. This script owns the mechanics so
# the invoking agent's per-run work stays "compose the JSON, run build" - the
# agent never authors board UI at invocation time.
#
# Usage:
#   fm-bearings-board.sh build <data.json> [--asked]
#   fm-bearings-board.sh refresh
#   fm-bearings-board.sh path
#
# build      --asked is what /bearings lavish runs: it serves the page, reopening
#            one he ended. Without it the run is a refresh that never brings the
#            page back: an ended page only gets its file rewritten, and an open
#            one is refreshed by Lavish from that file (THE PAGE IS NEVER BROUGHT
#            BACK below).
#            Validate the payload, drop the Captain's Call cards that are stale
#            (CAPTAIN'S CALL HYGIENE below), give every surviving decision card the standard
#            reconcile choice, and inject the result into a fresh copy of the
#            shipped template at the stable board path. Establish the Lavish
#            session on that board and PROVE it is live BEFORE binding and
#            arming its answer source, so a registered poll can never race a
#            session that does not exist or attach to one that has ended.
#            Bind to the keyed-answer intake (bin/fm-captain-hold.sh) ALWAYS
#            precedes arm, so the board can never produce an answer that has
#            nowhere to go (captain-hold-lifecycle's ordering rule, enforced
#            here rather than left to agent memory). Output starts with
#            `board: <path>`, then includes lavish-axi's session output and
#            the remaining status:
#              session: live | reopened | closed, not reopened
#              served: <path>
#              bound: <source-id>
#              armed: <source-id>            (first registration)
#              already-armed: <source-id>    (registration already present)
#              listening: <owner>            (only when a replacement was needed)
#            Every dropped card is named on stderr as a `dropped-landed-card:`
#            line, so a rebuild states what it removed instead of quietly
#            shrinking Captain's Call.
# path       Print the stable board path for this home.
#
# THE PAGE IS NEVER BROUGHT BACK. A plain build reads the server's session
# listing and calls no `lavish-axi <board>`. When the board is listed open, the
# rewritten file is all Lavish needs: it reloads an open page itself, restoring
# each card's selected answer and note, and the page keeps the card he was on and
# his dispatch picks. The armed listener stays as it is. When it is not listed
# open, the build writes the file, prints `session: closed, not reopened`, and
# opens, binds and arms nothing. A listing that cannot be read refuses.
#
# ONE PINNED ROW. While the page is open and holds at least one Captain's Call
# card, this home's backlog carries one captain-held `bearings-board-page-*` task
# at priority 0 with the page's local link, and its tailnet link when
# `tailscale serve` publishes the Lavish port. A rebuild updates that row in
# place and closes it when no card is left or the page is ended. A row closed by
# someone else comes back only with --asked, and a row set aside to a future UTC
# date is left untouched until then. Its id is kept in
# state/bearings-board.pin, it is never drawn as a card, and a failure to file it
# prints `pinned-row: not filed` without failing the build.
#
# A LIVE SESSION IS PROVED, NEVER ASSUMED. `lavish-axi <file>` exits 0 even
# when it refuses to reopen a session the captain ended from the browser,
# reporting `status: user-ended` with the same session id, so exit status alone
# cannot tell a live board from a dead one. build requires the server's fresh
# session listing to show the canonical board open and refuses rather than
# arming an ended session. After a reopen it retires the pre-reopen source
# generation through the guarded adapter path, arms a fresh registration, and
# accepts only the replacement listener as live. A registered board with no
# live owner also gets a replacement before build returns, because
# `already-armed` is not the same fact as `listening`.
#
# CAPTAIN'S CALL HYGIENE. build checks the cards against every home: one
# snapshot (bin/fm-fleet-snapshot.sh), each local second mate's own full task
# list, and the home that records each card's task
# (`bin/fm-captain-hold.sh open`); a task found only in a Done archive counts too.
# The home where the call is open owns the card, else one where the task is not
# done, so a finished task with the same id elsewhere takes no card from it.
# A decision card is dropped when its task is no longer an open captain call in
# that home, a credential card only when its task is done there, and any card
# when its hold is set aside to a future UTC date. A
# decision card whose task cannot be found open is also dropped when its work
# item, PR, or structured artifact/version subject appears among the payload's
# own landed rows; a newer published version also supersedes a version card. An
# open call is never dropped for a landed subject. A merge card is dropped when
# its PR reads as merged or closed, or, unless its PR reads open, when its PR is
# among the landed rows of any home or the payload, or its task among the landed
# rows of the home that owns it. The PR states are read together through
# bin/fm-pr-lib.sh under one 5 second limit; a card whose state is not read and
# that did not land is kept and prints
# `coverage-unknown: <key> (pull request state unread)`. Each surviving decision
# card gets `owner` (`main` or the second mate's id), never taken from the
# payload.
# A task whose state cannot be established is kept, because a call wrongly
# hidden is worse than a card wrongly shown. A second mate home that cannot be
# read, or a remote one whose summary list was cut, keeps its cards and prints
# `coverage-unknown: <home>`. When the fleet snapshot fails, the build reads only
# this home's own task list, prints
# `coverage-unknown: fleet snapshot unavailable`, and refuses if that list cannot
# be read either. Cleanup is therefore a normal rebuild effect rather than a
# committed migration or direct state mutation.
# KNOWN LIMIT: a remote second mate is read only through its published summary,
# which does not list answered calls, so a card for a call closed there is kept,
# and only the calls inside its bounded list are checked for a missing card.
#
# THE OPEN-TASK COUNT. build sets the payload's `open_tasks` from
# `bin/fm-fleet-snapshot.sh --open-tasks`, whose header owns what is counted, and
# the page shows that total, its split and every home left out of it; a count
# that cannot be made shows as unknown. The composer supplies no task count:
# `open_tasks` and the retired `charted_more` are overwritten or removed. build
# sets `open_tasks.unlisted`, the counted Queued tasks left once each card and
# each non-warning Charted Next row has taken out at most one with its id, which
# the page reports as more queued. Each home left out of the count prints
# `uncounted: <id> (<reason>)` on stderr, and a count that cannot be made prints
# `coverage-unknown: open task count unavailable`; neither stops the build.
#
# NOTHING OPEN IS LEFT OFF. A call open for him now in any home (bucket `live`
# or `aged`) with no card left on the page stops the build before the page is
# touched, naming each one `missing-card: <home>/<task>`; a call blocked on other
# work needs no card. One task id open in two homes refuses and names both.
# Only `refresh` publishes past a missing card (RE-CHECKS ON A CARD below).
#
# RE-CHECKS ON A CARD. A decision card whose open call has a pending reconcile
# request in the home that owns it gets `recheck`, the request time, never taken
# from the payload, and the page shows the re-check as under way since then. Each
# published build keeps its input payload in state/bearings-board.payload.json.
# `refresh`, which bin/fm-procevent.sh runs when it stores a request, builds that
# payload again and only rewrites the page file. A call opened since that build
# gets no card until the next build. When the page or the kept payload has been
# replaced by the time it is ready to publish, it changes nothing.
#
# ANSWERS ON A CARD. build gives a card the replies stored for its task by
# `fm-procevent-lavish.sh reply --card`, as `replies: [{at, text}]`, never taken
# from the payload, and removes the stored replies of every card no longer shown.
#
# BEFORE AND AFTER. Every decision card ends up with non-empty `today` (what
# happens now) and `after` (what happens once the recommended option is picked)
# strings, which the page shows side by side. A write-up that has them supplies
# them and replaces the card's copy; otherwise the card carries them. A card
# left without either is refused by its key and the missing field.
#
# OPTION ORDER. build puts a decision card's recommended option first and keeps
# the other options in payload order.
#
# DECISION WRITE-UPS. A decision card MAY carry `brief`, the write-up of the
# call, in the shape bin/fm-decision-brief-lib.sh owns. The card's front shows
# the question, the before and after boxes, what was seen and not checked, each
# option's consequence and catch, and the reason for the pick; ADDRESSES below
# says how its `page` shows.
# The not-checked line is left out when it says `nothing`, and reads `not stated`
# when a write-up with before and after lines has none. More details keeps the
# background, the date raised and the evidence; why it matters sits there too
# when the write-up has both before and after lines, and on the front otherwise.
# The write-up is stored with the hold (`fm-captain-hold.sh hold --brief-file`),
# so build fills each surviving decision card the main home owns from its stored
# record by task id, replacing any copy the composer attached. A card no home has
# takes it too when every home was read; an unknown owner takes none. The stored write-up also owns that
# card's options (value, label, consequence, catch) and recommendation in place
# of the composer's, and the answer sent is still the option's value. A card with
# no stored write-up keeps its own options and whatever valid `brief` the payload
# gave it. When the card's `after` is the composer's (a stored write-up without an
# `after` line, or a write-up the composer attached) and the write-up recommends
# an option, `recommend_value` must name that one, because `after` describes that
# pick: build refuses a missing or different value, naming the card key and both
# values. A stored write-up with an `after` line replaces the composer's pick
# without that check. A write-up with no recommendation clears
# `recommend_value`. Only `decision` cards carry one.
#
# ADDRESSES. A card MAY carry `page`, an http or https address. Every http or
# https address in the card or its write-up, `page` included, is clickable on the
# front: where it stands in the text, or else once in the card's links row.
#
# BOTH ADDRESSES OF A LAVISH PAGE. Beside a local Lavish session address
# (http://127.0.0.1:<port>/session/<id>, or localhost) the page shows the tailnet
# address of the same session, once per card or row, unless that card or row
# already holds it. build sets the payload's `tailnet` ({port: origin}, never the
# composer's) from `tailscale serve`, read at most once per build; a port it does
# not publish shows the local address alone. A row holding a local Lavish
# session address shows its whole text.
#
# THE RECONCILE CHOICE. Every decision card carries the standard `reconcile`
# option and a text box (`allow_freeform`), both set here so the guarantee does not depend on the composer's
# memory, and the payload validator reserves that value across every card type.
# The validator's reservation scope must equal the adapter's reconcile
# classification scope, which is all card types because the captured payload
# carries no card type. Its meaning, and the reason it can never reach the
# keyed-answer intake as a blind close, are owned by
# docs/captain-hold-lifecycle.md.
#
# Validation is fail-closed: the payload must be valid JSON with
# schema=fm-bearings-board.v1 and every renderer-consumed field must satisfy
# the fm-bearings-board.v1 types and item invariants below. Every fleet row and
# Captain's Call item explicitly carries `repo`; the composer fills it from the
# snapshot and task records wherever known, and uses null or an empty string
# only as the deliberate genuinely-no-repo marker. In that exceptional case
# the template may display the routing id. Anything else refuses before the
# existing board is touched.
#
# Every Underway row likewise carries a non-empty `name`: the durable task name
# when known, otherwise its durable identifier.
# A Charted Next row MAY carry `filed`, the durable filed date (YYYY-MM-DD, or
# that date with a UTC timestamp) the template orders the section by, newest
# first; a row with no comparable date keeps its payload order after every dated
# row. Anything else in that field refuses rather than sorting on garbage.
# A Charted Next row's `title` and `reason` are the full, untruncated text -
# the composer fills them from the snapshot's `--fields gate-text` columns -
# and the template wraps them rather than clipping either one.
#
# The board path is stable - $FM_HOME/.lavish/bearings-board.html - so a
# re-invocation rebuilds the same file in place, which keeps the same Lavish
# session URL and the same canonical process-event source id. Injection escapes
# every `<` in the compact JSON as the \u003c string escape, so a payload string
# containing "</script>" can never terminate the data block early.
#
# FM_BEARINGS_BOARD_TEMPLATE overrides the shipped template path (tests only).
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
REPLY_DIR="$STATE/board-replies"
PIN_FILE="$STATE/bearings-board.pin"
PIN_PREFIX=bearings-board-page-
PAYLOAD_KEPT="$STATE/bearings-board.payload.json"
# Hard links `refresh` holds on the payload and page it started from; every
# writer replaces those files, so -ef tells whether one has been replaced.
HELD_PAYLOAD=
HELD_BOARD=

# shellcheck source=bin/fm-timeout-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-landed-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-landed-lib.sh"
# shellcheck source=bin/fm-decision-brief-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-decision-brief-lib.sh"

TEMPLATE="${FM_BEARINGS_BOARD_TEMPLATE:-$SCRIPT_DIR/../.agents/skills/bearings/assets/board-template.html}"
PLACEHOLDER='__FM_BEARINGS_BOARD_DATA__'
BOARD_SCHEMA=fm-bearings-board.v1

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

fail() {
  printf 'fm-bearings-board: %s\n' "$*" >&2
  exit 1
}

board_path() { printf '%s/.lavish/bearings-board.html\n' "$FM_HOME"; }

validate_payload() {  # <data.json>
  jq -e --arg schema "$BOARD_SCHEMA" "$FM_DECISION_BRIEF_JQ_DEFS"'
    def nonempty_string: type == "string" and length > 0;
    def slug($max): type == "string" and test("^[A-Za-z0-9._-]{1," + ($max | tostring) + "}$");
    def repo_marker: has("repo") and (.repo == null or (.repo | type == "string"));
    def name_marker: has("name") and (.name | nonempty_string);
    def valid_filed:
      . as $filed
      | type == "string"
      and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}(T[0-9]{2}:[0-9]{2}:[0-9]{2}Z)?$")
      and (if test("T")
        then try ((fromdateiso8601 | strftime("%Y-%m-%dT%H:%M:%SZ")) == $filed) catch false
        else try (((. + "T00:00:00Z") | fromdateiso8601 | strftime("%Y-%m-%d")) == $filed) catch false
        end);
    def optional_filed:
      (has("filed") | not) or (.filed == null) or (.filed | valid_filed);
    def optional_string($name): (has($name) | not) or (.[$name] | type == "string");
    def optional_https_url($name):
      (has($name) | not)
      or (.[$name]
        | type == "string"
          and test("^https://[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?(?::[0-9]{1,5})?(?:[/?#][^[:space:]]*)?$"));
    def version: type == "string" and test("^(0|[1-9][0-9]{0,8})\\.(0|[1-9][0-9]{0,8})\\.(0|[1-9][0-9]{0,8})$");
    def optional_subject:
      (has("subject") | not)
      or (.subject
        | type == "object"
          and (keys | sort) == ["artifact", "version"]
          and (.artifact | slug(128))
          and (.version | version));
    def call_item:
      type == "object"
      and (.key | slug(128))
      and (.type == "decision" or .type == "merge" or .type == "credential")
      and repo_marker
      and (.title | nonempty_string)
      and (.options | type == "array")
      and ((.options | length) > 0 or .allow_freeform == true)
      and ([.options[]
        | type == "object"
          and (.value | slug(128))
          and (.label | nonempty_string)
          and optional_string("hint")] | all)
      and (optional_string("about"))
      and (optional_string("decide"))
      and (optional_string("detail"))
      and ((has("page") | not) or (.page | brief_address))
      and (optional_https_url("pr_url"))
      and optional_subject
      and (if has("subject") then .type == "decision" else true end)
      and ((has("brief") | not) or (.brief == null) or (.type == "decision" and (.brief | brief_valid)))
      and (optional_string("freeform_hint"))
      and ((has("close") | not) or (.close == "done" or .close == "release"))
      and ((has("allow_freeform") | not) or (.allow_freeform | type == "boolean"))
      and ((has("recommend_value") | not)
        or ((.recommend_value | slug(128))
          and (.recommend_value as $recommend
            | ([.options[].value] | index($recommend) != null))))
      and ([.options[].value] | index("reconcile") == null)
      and (if .type == "merge" then (.risk | nonempty_string) else true end);
    def underway_item:
      type == "object" and repo_marker and name_marker and (.id | nonempty_string)
      and (.state | nonempty_string) and (.doing | nonempty_string) and (.kind | nonempty_string);
    def landed_item:
      type == "object" and repo_marker and (.id | nonempty_string)
      and (.what | nonempty_string) and (.owner | nonempty_string)
      and optional_https_url("pr_url")
      and optional_subject;
    def charted_item:
      type == "object" and repo_marker and (.id | slug(128))
      and (.title | nonempty_string) and (.reason | type == "string")
      and (.dispatchable | type == "boolean")
      and ((has("kind") | not) or (.kind == "queued" or .kind == "warning"))
      and optional_filed
      and (if .kind == "warning" then .dispatchable == false else true end);
    type == "object"
    and (.schema == $schema)
    and (.home | nonempty_string)
    and (.generated | nonempty_string)
    and (.prs_live | type == "boolean")
    and (.captains_call | type == "array")
    and (.underway | type == "array")
    and (.landed | type == "array")
    and (.charted | type == "array")
    and ((has("charted_warning_more") | not)
      or ((.charted_warning_more | type == "number") and (.charted_warning_more >= 0) and (.charted_warning_more | floor == .)))
    and ([.captains_call[] | call_item] | all)
    and ([.underway[] | underway_item] | all)
    and ([.landed[] | landed_item] | all)
    and ([.charted[] | charted_item] | all)
  ' "$1" >/dev/null
}

# One line per before/after box a decision card would lose. It reads the
# effective payload, where a stored write-up has already supplied its own.
missing_before_after() {  # <data.json>
  jq -r '
    .captains_call[]
    | select(.type == "decision")
    | . as $card
    | ("today", "after")
    | . as $field
    | select($card[$field] | (type == "string" and test("[^[:space:]]")) | not)
    | "card \($card.key) is missing \"\($field)\""
  ' "$1"
}

# --- Lavish session liveness -------------------------------------------------
# Verified against lavish-axi 0.1.61. `lavish-axi <file>` EXITS 0 even when it
# refuses to reopen a session the captain ended from the browser, reporting
# `status: user-ended` and the same session id, so an exit-code check alone
# cannot tell a live board from a dead one. The establish status is an initial
# signal only; the server's fresh session listing must also show the canonical
# board open before the build may bind or arm its source.

board_realpath() {  # <board>
  perl -MCwd=realpath -e '$p = realpath($ARGV[0]); defined($p) or exit 1; print "$p\n"' "$1" 2>/dev/null
}

lavish_status_field() {  # <lavish-axi output>
  printf '%s\n' "$1" | sed -n 's/^[[:space:]]*status:[[:space:]]*//p' | head -1 | tr -d '"'
}

# The server's own listing, keyed on the canonical artifact path. Rows are
# `<file>,<status>,"<url>",<pending>`, and only a live session is listed `open`.
# Prints that session's URL. 1 means not listed open, 2 that the listing could
# not be read.
lavish_session_listed_open() {  # <canonical-board-path>
  local listing
  listing=$(lavish-axi 2>/dev/null) || return 2
  printf '%s\n' "$listing" | awk -v path="$1" '
    { line = $0; sub(/^[[:space:]]+/, "", line) }
    index(line, path ",") == 1 {
      rest = substr(line, length(path) + 2)
      split(rest, field, ",")
      if (field[1] == "open") { found = 1; url = field[2]; gsub(/"/, "", url) }
    }
    END { if (found) print url; exit found ? 0 : 1 }
  '
}

lavish_board_live() {  # <establish output> <canonical-board-path>
  lavish_session_listed_open "$2" >/dev/null
}

# Establish the board session and PROVE it is live before anything arms a poll
# on it. A session the captain ended is reopened once - the captain asked for
# this board, which is exactly the attention `--reopen` exists for - and a
# session that is still not live after that refuses the build rather than
# arming a poll that can never attach.
establish_board_session() {  # <board>
  local board=$1 real out status version
  BOARD_SESSION_REOPENED=0
  real=$(board_realpath "$board") || fail "cannot resolve the board path: $board"
  out=$(lavish-axi "$board") || fail "cannot establish the board Lavish session"
  printf '%s\n' "$out"
  if lavish_board_live "$out" "$real"; then
    printf 'session: live\n'
    return 0
  fi
  out=$(lavish-axi "$board" --reopen) || fail "cannot reopen the ended board Lavish session"
  printf '%s\n' "$out"
  if lavish_board_live "$out" "$real"; then
    BOARD_SESSION_REOPENED=1
    printf 'session: reopened\n'
    return 0
  fi
  status=$(lavish_status_field "$out")
  version=$(lavish-axi --version 2>/dev/null | tr -d '[:space:]')
  fail "the board Lavish session is not live after reopening it (lavish-axi ${version:-version-unknown} reported status ${status:-none}); refusing to arm a poll on an ended session"
}

# --- The page's pinned row -----------------------------------------------------

# What `tailscale serve` publishes, read at most once. Call it in this shell, not
# in a substitution, before tailnet_url.
SERVE_READ=0
SERVE_STATUS=
read_serve() {
  [ "$SERVE_READ" = 0 ] || return 0
  SERVE_READ=1
  command -v tailscale >/dev/null 2>&1 || return 0
  SERVE_STATUS=$(fm_run_timed 2 tailscale serve status --json 2>/dev/null) || SERVE_STATUS=
}

# The address of the same session on this machine's tailnet, when `tailscale
# serve` publishes the port the local address uses. Prints nothing otherwise.
tailnet_url() {  # <local-session-url>
  local port path host
  [[ "$1" =~ ^http://[^/]+:([0-9]+)(/.*)$ ]] || return 0
  port=${BASH_REMATCH[1]}
  path=${BASH_REMATCH[2]}
  host=$(printf '%s' "$SERVE_STATUS" | jq -r --arg port "$port" '
    [.Web // {} | to_entries[]
      | select((.value.Handlers["/"].Proxy // "") | test(":" + $port + "/?$"))
      | .key][0] // empty' 2>/dev/null) || return 0
  [ -z "$host" ] || printf 'https://%s%s\n' "${host%:443}" "$path"
}

# Set TAILNET to {port: tailnet origin} for the local Lavish session addresses in
# <payload.json>.
tailnet_ports() {  # <payload.json>
  local ports port origin
  TAILNET='{}'
  ports=$(jq -r '[.. | strings
    | scan("http://(?:127\\.0\\.0\\.1|localhost):([0-9]+)/session/") | .[0]] | unique[]' "$1") || return 1
  [ -n "$ports" ] || return 0
  read_serve
  while IFS= read -r port; do
    origin=$(tailnet_url "http://127.0.0.1:$port/")
    [ -z "$origin" ] || TAILNET=$(jq -c --arg port "$port" --arg origin "${origin%/}" \
      '.[$port] = $origin' <<< "$TAILNET") || return 1
  done <<< "$ports"
}

pinned_row_close() {  # <task-id-or-empty>
  local rc=0
  [ -n "$1" ] || return 0
  # A row no longer in the backlog is already closed.
  "$SCRIPT_DIR/fm-captain-hold.sh" open "$1" --distinguish-absent >/dev/null 2>&1 || rc=$?
  if [ "$rc" -ne 3 ] && ! "$SCRIPT_DIR/fm-tasks-axi.sh" "done" "$1" >/dev/null 2>&1; then
    printf 'pinned-row: not closed (%s)\n' "$1" >&2
    return 1
  fi
  rm -f -- "$PIN_FILE"
}

# True for a `hold --until` date later than today, in UTC.
set_aside() {  # <until-or-->
  local today=${FM_SNAPSHOT_NOW:-$(date -u +%Y-%m-%d)}
  [[ "$1" =~ ^[0-9] ]] && [[ "$1" > "${today%%T*}" ]]
}

# Keep exactly one pinned row for the page, or none. An empty <url> means the
# page is not open. Never fails the build: the page is already published.
pinned_row() {  # <card-count> <asked-0-or-1> <local-session-url>
  local cards=$1 asked=$2 url=$3 id='' rc=0 until='' tail reason
  [ ! -f "$PIN_FILE" ] || IFS= read -r id < "$PIN_FILE" || true
  case "$id" in "$PIN_PREFIX"*[!A-Za-z0-9._-]*) id= ;; "$PIN_PREFIX"*) ;; *) id= ;; esac
  if [ -n "$id" ]; then
    until=$("$SCRIPT_DIR/fm-captain-hold.sh" open "$id" --until 2>/dev/null) || rc=$?
    [ "$rc" -ne 0 ] || ! set_aside "$until" || return 0
  fi
  if [ -z "$url" ] || [ "$cards" -eq 0 ]; then
    pinned_row_close "$id" || true
    return 0
  fi
  if [ -n "$id" ]; then
    case "$rc" in
      0) ;;
      1)
        [ "$asked" = 1 ] || return 0
        pinned_row_close "$id" || return 0
        id=
        ;;
      *) printf 'pinned-row: not filed (cannot read %s)\n' "$id" >&2; return 0 ;;
    esac
  fi
  [ -n "$id" ] || id=$PIN_PREFIX$(date +%s)-$$
  read_serve
  tail=$(tailnet_url "$url")
  reason="Board page open, cards to answer: $cards. Open it: $url${tail:+ or $tail}. It closes by itself when no card is open or the page is ended."
  if ! { "$SCRIPT_DIR/fm-captain-hold.sh" hold "$id" --title "Bearings board page" --reason "$reason" >/dev/null \
    && (umask 077; mkdir -p "$STATE" && printf '%s\n' "$id" > "$PIN_FILE") \
    && "$SCRIPT_DIR/fm-tasks-axi.sh" update "$id" --priority 0 >/dev/null; }; then
    printf 'pinned-row: not filed (%s)\n' "$id" >&2
  fi
}

# --- Captain's Call hygiene ---------------------------------------------------
# A call that is closed, set aside or already shipped is not a live card, and a
# live call must have one. All checks use exact structured identities; unknown
# state keeps the card.

# Run a bin/ script as the home at <home>, with none of this one's directories.
as_home() {  # <home> <script> [args...]
  local home=$1 script=$2
  shift 2
  env -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE \
    -u FM_PROJECTS_OVERRIDE FM_HOME="$home" "$SCRIPT_DIR/$script" "$@"
}

# One `open` probe of the home at <home>, or of this one when <home> is empty:
# prints "open <until|->", "done", "closed" (not done, not held for him),
# "absent" or "unknown".
probe_call() {  # <home> <task-id> [--archived]
  local home=$1 task=$2 out rc=0
  shift 2
  if [ -n "$home" ]; then
    out=$(as_home "$home" fm-captain-hold.sh open "$task" --distinguish-absent --distinguish-done --until "$@" 2>/dev/null) || rc=$?
  else
    out=$("$SCRIPT_DIR/fm-captain-hold.sh" open "$task" --distinguish-absent --distinguish-done --until "$@" 2>/dev/null) || rc=$?
  fi
  case "$rc" in
    0) printf 'open %s\n' "${out##*$'\n'}" ;;
    1) printf 'closed\n' ;;
    3) printf 'absent\n' ;;
    4) printf 'done\n' ;;
    *) printf 'unknown\n' ;;
  esac
}

# The captain calls and the landed rows among one home's backlog records.
HOME_ROWS_JQ='def captain_calls: [.[]
    | select(.structured and .state != "done" and .hold_kind == "captain")
    | {id, until:(.hold_until // "-"), bucket:.hold_bucket}];
  def landed_rows: [.[] | select(landed_record) | {id, pr_url}];
  def own_home: .backlog.records
    | {main_open:[captain_calls[] | select(.bucket == "live" or .bucket == "aged") | .id],
       landed:landed_rows};'

# The parts of every home that the cards are checked against. A local second
# mate is read from its own task list, because its published summary is bounded;
# only a remote one is read from that summary. Without a fleet snapshot the parts
# are this home's own, and 1 means those cannot be read either.
homes_view() {
  local snapshot view id home
  if ! { snapshot=$(FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-fleet-snapshot.sh" --json 2>/dev/null) \
    && view=$(printf '%s' "$snapshot" | jq -c "$FM_LANDED_JQ_DEFS$HOME_ROWS_JQ"'
      {mates:[.secondmate_current.records[]
         | (.provenance.selected == "structured-home") as $readable
         | {id, home:(.home // ""), remote:(.remote // false), readable:$readable,
            cut:($readable and ((.counts.queued // 0) > (.queued | length)
              or (.counts.decisions_open // 0) > (.decisions_open | length))),
            open:[.queued[] | select(.hold_kind == "captain")
              | {id, until:(.hold_until // "-"), bucket:.hold_bucket}],
            landed:[.landed[] | {id, pr_url}]}],
       registry:(.secondmate_current.registry.available == true and .secondmate_current.registry.complete == true),
       truncated:(.secondmate_current.truncated // 0)} + own_home'); }; then
    FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-fleet-snapshot.sh" --contribution-input 2>/dev/null \
      | jq -ce "$FM_LANDED_JQ_DEFS$HOME_ROWS_JQ"'
          {mates:[], registry:true, truncated:0, snapshot:false} + own_home'
    return
  fi
  {
    printf '%s\n' "$view"
    while IFS=$'\t' read -r id home; do
      if [ -z "$home" ] \
        || ! as_home "$home" fm-fleet-snapshot.sh --contribution-input 2>/dev/null \
          | jq -ce --arg id "$id" "$FM_LANDED_JQ_DEFS$HOME_ROWS_JQ"'
              select(.backlog.present)
              | {id:$id, readable:true, cut:false,
                 open:(.backlog.records | captain_calls),
                 landed:(.backlog.records | landed_rows)}'; then
        jq -cn --arg id "$id" '{id:$id, cut:true}'
      fi
    done < <(jq -r '.mates[] | select(.remote | not) | [.id, .home] | @tsv' <<< "$view")
  } | jq -s -c '.[1:] as $own | .[0]
    | .mates |= map(.id as $id | . + (first($own[] | select(.id == $id)) // {}))'
}

# Where <task-id> is recorded, one "<owner> <state>" line per home that has it.
# Returns 1 with no line when a mate gave no answer and no home has it unfinished.
call_owners() {  # <view-json-file> <task-id>
  local view=$1 task=$2 main found='' listed id home remote state
  main=$(probe_call '' "$task")
  case "$main" in
    absent) ;;
    unknown) return 0 ;;
    *) found="main $main"$'\n' ;;
  esac
  listed=$(jq -r --arg task "$task" '.mates[] | select(.readable)
    | select((.open | any(.id == $task)) or (.landed | any(.id == $task)))
    | [.id, .remote, ([.open[] | select(.id == $task) | .until][0] // "done"), .home] | @tsv' "$view")
  if [ -n "$listed" ]; then
    while IFS=$'\t' read -r id remote state home; do
      if [ "$remote" = true ]; then
        [ "$state" = "done" ] || state="open $state"
      else
        state=$(probe_call "$home" "$task")
      fi
      [ "$state" = absent ] || found=$found"$id $state"$'\n'
    done <<< "$listed"
  fi
  # A mate's list names no unfinished task that is not held for him.
  if ! grep -q ' open ' <<< "$found"; then
    found=$found$(scan_mates "$view" "$task")
    # A call closed long enough ago has left the list for the Done archive.
    if [ -z "$found" ]; then
      if [ "$(probe_call '' "$task" --archived)" = "done" ]; then
        found='main done'
      else
        found=$(scan_mates "$view" "$task" --archived)
      fi
    fi
  fi
  if grep -q ' unknown$' <<< "$found" && ! grep -Eq ' (open .*|closed)$' <<< "$found"; then
    return 1
  fi
  sed '/ unknown$/d' <<< "$found"
}

scan_mates() {  # <view-json-file> <task-id> [--archived]
  local view=$1 task=$2 id home state
  shift 2
  while IFS=$'\t' read -r id home; do
    [ -n "$id" ] || continue
    state=$(probe_call "$home" "$task" "$@")
    [ "$state" = absent ] || printf '%s %s\n' "$id" "$state"
  done < <(jq -r '.mates[] | select(.readable and (.remote | not)) | [.id, .home] | @tsv' "$view")
}

# Every call that is open for him now, in any home, one "<owner> <task-id>" line.
open_calls() {  # <view-json-file>
  jq -r '(.main_open[] | "main \(.)"),
    (.mates[] | select(.readable) | .id as $id | .open[]
      | select(.bucket == "live" or .bucket == "aged") | "\($id) \(.id)")' "$1"
}

# "<url><TAB>merged|closed|open" for each merge card's pull request, all read at
# once under one time limit. A read that fails or does not finish prints nothing.
merge_pr_states() {  # <data.json>
  local dir url
  local -a urls=()
  while IFS= read -r url; do
    [ -z "$url" ] || urls+=("$url")
  done < <(jq -r '[.captains_call[] | select(.type == "merge") | .pr_url // empty] | unique[]' "$1")
  [ "${#urls[@]}" -gt 0 ] || return 0
  dir=$(umask 077; mktemp -d "${TMPDIR:-/tmp}/fm-bearings-prs.XXXXXX") || return 1
  # shellcheck disable=SC2016  # The inner script expands after bash -c receives positional args.
  fm_run_timed 5 env FM_HOME="$FM_HOME" bash -c '
    . "$1/fm-pr-lib.sh"
    dir=$2
    shift 2
    n=0
    for url in "$@"; do
      n=$((n + 1))
      (
        fm_pr_url_parse "$url" || exit 0
        case "$FM_PR_PROVIDER" in
          github) fm_pr_github_read_record "$FM_PR_HOST" "$FM_PR_OWNER" "$FM_PR_REPO" "$FM_PR_NUMBER" ;;
          gitlab) fm_pr_gitlab_read_record "$FM_PR_HOST" "$FM_PR_PATH" "$FM_PR_NUMBER" ;;
          forgejo) fm_pr_forgejo_read_record "$FM_PR_HOST" "$FM_PR_PATH" "$FM_PR_NUMBER" ;;
          gerrit) fm_pr_gerrit_read_record "$FM_PR_HOST" "$FM_PR_NUMBER" ;;
          *) exit 0 ;;
        esac || exit 0
        state=$FM_PR_RECORD_STATE
        [ "$FM_PR_RECORD_MERGED" != true ] || state=merged
        case "$state" in
          merged) ;;
          CLOSED|closed|ABANDONED) state=closed ;;
          OPEN|open|opened|NEW) state=open ;;
          *) exit 0 ;;
        esac
        printf "%s\t%s\n" "$url" "$state" > "$dir/$n.state"
      ) &
    done
    wait
  ' _ "$SCRIPT_DIR" "$dir" "${urls[@]}" </dev/null >/dev/null 2>&1 || true
  cat "$dir"/*.state 2>/dev/null || true
  rm -rf -- "$dir"
}

# The time of <task-id>'s pending reconcile request in the home that owns it, or
# nothing.
recheck_since() {  # <view-json-file> <owner> <task-id>
  local home list
  if [ "$2" = main ]; then
    list=$("$SCRIPT_DIR/fm-captain-hold.sh" reconcile list 2>/dev/null) || return 0
  else
    home=$(jq -r --arg id "$2" '.mates[] | select(.id == $id and (.remote | not)) | .home' "$1")
    [ -n "$home" ] || return 0
    list=$(as_home "$home" fm-captain-hold.sh reconcile list 2>/dev/null) || return 0
  fi
  awk -F'\t' -v task="$3" '$1 == task { sub(/^requested=/, "", $2); print $2; exit }' <<< "$list"
}

# Check the cards against every home. Writes the verdicts to <dest> as
# `drop<TAB>key<TAB>reason`, `owner<TAB>key<TAB>home`, `held<TAB>key` (a decision
# card whose call is open), `recheck<TAB>key<TAB>time` (its pending reconcile
# request), `writeup<TAB>key` (a decision card that may take the
# main home's stored write-up) and `call<TAB>home<TAB>task` (a call open for him
# now) lines, and refuses when one task id is open in two homes.
check_homes() {  # <data.json> <dest>
  local data=$1 dest=$2 view unread key type task pr prs pr_state owners unsure live unfinished owner state reason open twice since
  view=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-bearings-homes.XXXXXX") || return 1
  homes_view > "$view" || { rm -f -- "$view"; return 1; }
  unread=$(jq -r '(if .snapshot == false then "fleet snapshot unavailable" else empty end),
    (.mates[] | select((.readable | not) or .cut) | .id),
    (if .registry then empty else "second mate registry" end),
    (if .truncated > 0 then "\(.truncated) second mate home(s) not read" else empty end)
    | "coverage-unknown: \(.)"' "$view")
  [ -z "$unread" ] || printf '%s\n' "$unread" >&2
  prs=$(merge_pr_states "$data") || return 1
  : > "$dest"
  while IFS=$'\t' read -r key type task pr; do
    case "$key" in
      "$PIN_PREFIX"*) printf 'drop\t%s\tthe board page\047s own row\n' "$key" >> "$dest"; continue ;;
    esac
    unsure=
    owners=$(call_owners "$view" "$task") || unsure=1
    owner=
    reason=
    if [ -n "$owners" ]; then
      live=$(printf '%s\n' "$owners" | awk '$2 == "open"')
      if [ -n "$live" ]; then
        [ "$(printf '%s\n' "$live" | wc -l)" -eq 1 ] \
          || { rm -f -- "$view"; fail "task $task is in two homes: $(printf '%s\n' "$live" | cut -d' ' -f1 | paste -sd' ' -)"; }
        owners=$live
      else
        unfinished=$(printf '%s\n' "$owners" | awk '$2 != "done"')
        owners=${unfinished:-$owners}
      fi
      owners=${owners%%$'\n'*}
      owner=${owners%% *}
      state=${owners#* }
      if [ "$type" = decision ]; then
        printf 'owner\t%s\t%s\n' "$key" "$owner" >> "$dest"
        if [ -n "$live" ]; then
          printf 'held\t%s\n' "$key" >> "$dest"
          since=$(recheck_since "$view" "$owner" "$task")
          [ -z "$since" ] || printf 'recheck\t%s\t%s\n' "$key" "$since" >> "$dest"
        fi
      fi
      case "$state" in
        done) [ "$type" = merge ] || reason='no longer an open captain call' ;;
        closed) [ "$type" != decision ] || reason='no longer an open captain call' ;;
        'open '*) ! set_aside "${state#open }" || reason="set aside until ${state#open }" ;;
      esac
    fi
    if [ "$type" = decision ] && { [ "$owner" = main ] || { [ -z "$owner" ] && [ -z "$unread$unsure" ]; }; }; then
      printf 'writeup\t%s\n' "$key" >> "$dest"
    fi
    if [ -z "$reason" ] && [ "$type" = merge ]; then
      pr_state=$(awk -F'\t' -v url="$pr" '$1 == url { print $2 }' <<< "$prs")
      if [ "$pr_state" != open ]; then
        if jq -e --arg task "$task" --arg pr "$pr" --arg owner "$owner" --slurpfile data "$data" '
          (if $owner == "main" then .landed else [.mates[] | select(.id == $owner) | .landed[]] end
            | any(.id == $task))
          or ([.landed[], .mates[].landed[], $data[0].landed[]]
            | any(.pr_url != null and .pr_url == $pr))' "$view" >/dev/null; then
          reason='pull request or task already landed'
        else
          case "$pr_state" in
            merged) reason='pull request merged' ;;
            closed) reason='pull request closed' ;;
            *) [ "$pr" = - ] || printf 'coverage-unknown: %s (pull request state unread)\n' "$key" >&2 ;;
          esac
        fi
      fi
    fi
    [ -z "$reason" ] || printf 'drop\t%s\t%s\n' "$key" "$reason" >> "$dest"
  done < <(jq -r '.captains_call[] | [.key, .type,
    (if .type == "merge" then (.task_id // (.key | ltrimstr("merge."))) | tostring else .key end),
    (.pr_url // "-")] | @tsv' "$data")

  open=$(open_calls "$view" | awk -v prefix="$PIN_PREFIX" 'index($2, prefix) != 1')
  rm -f -- "$view"
  twice=$(printf '%s\n' "$open" | awk 'NF { owners[$2] = owners[$2] " " $1; n[$2]++ }
    END { for (task in n) if (n[task] > 1) printf "task %s is in two homes:%s\n", task, owners[task] }')
  [ -z "$twice" ] || fail "${twice//$'\n'/; }"
  printf '%s\n' "$open" | awk 'NF { printf "call\t%s\t%s\n", $1, $2 }' >> "$dest"
}

# Every call open for him now must have a card among those the page will show.
check_coverage() {  # <effective.json> <verdicts>
  local shown kind owner task missing=''
  shown=$(jq -r "$CARD_IDS_JQ"' .captains_call[] | card_ids[]' "$1") || return 1
  while IFS=$'\t' read -r kind owner task; do
    [ "$kind" = call ] || continue
    grep -Fxq -- "$task" <<< "$shown" || missing=$missing"missing-card: $owner/$task"$'\n'
  done < "$2"
  [ -z "$missing" ] || {
    printf '%s' "$missing" >&2
    rm -f -- "$1" "$2"
    fail "open calls have no card; the board is unchanged"
  }
}

# The main home's stored write-up of every card that may take it, keyed by task id.
stored_briefs() {  # <verdicts>
  local key brief out='{}'
  while IFS= read -r key; do
    [ -n "$key" ] || continue
    brief=$(fm_decision_brief_read "$DATA" "$key") || continue
    out=$(jq -c --arg key "$key" --argjson brief "$brief" '. + {($key): $brief}' <<< "$out") || return 1
  done < <(awk -F'\t' '$1 == "writeup" { print $2 }' "$1")
  printf '%s\n' "$out"
}

# The task ids a card answers for: its key, and a merge card's task.
CARD_IDS_JQ='def card_ids: [.key] + (if .type == "merge"
  then [(.task_id // empty | tostring), (.key | ltrimstr("merge."))] else [] end) | unique;'

# The replies kept for each task, as one {task-id: [{at, text}]} document.
stored_replies() {
  local file id entries all='{}'
  for file in "$REPLY_DIR"/*.jsonl; do
    [ -f "$file" ] && [ ! -L "$file" ] || continue
    id=${file##*/}
    id=${id%.jsonl}
    entries=$(jq -R -c 'fromjson?
      | select(type == "object" and (.text | type) == "string" and (.at | type) == "string"
          and (.at | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$")))
      | {at, text:(.text | gsub("[\\x00-\\x08\\x0b-\\x1f\\x7f]"; "") | .[0:4000] | sub("\\s+$"; ""))}
      | select(.text != "")' "$file" | jq -s -c .) || continue
    all=$(jq -c --arg id "$id" --argjson entries "$entries" '.[$id] = $entries' <<< "$all") || return 1
  done
  printf '%s\n' "$all"
}

# A reply leaves with its card.
prune_replies() {  # <effective-payload-json>
  local file id shown
  shown=$(printf '%s' "$1" | jq -r "$CARD_IDS_JQ"' .captains_call[] | card_ids[]') || return 0
  for file in "$REPLY_DIR"/*.jsonl; do
    [ -f "$file" ] || continue
    id=${file##*/}
    grep -Fxq -- "${id%.jsonl}" <<< "$shown" || rm -f -- "$file"
  done
}

# Drop every stale card, then give every surviving decision card its
# option order, text box and the standard reconcile choice.
# Doing it here makes each one a property of the board rather than of the composer's
# memory; the validator prevents duplicate decision options.
effective_payload() {  # <data.json> <dest.json> <verdicts>
  local data=$1 dest=$2 verdicts=$3 landed_keys key reason drop='' tmp owners rechecks briefs conflicts replies
  landed_keys=$(jq -r '
    def version_parts: split(".") | map(tonumber);
    . as $payload
    | $payload.captains_call[]
      | select(.type == "decision")
      | . as $card
      | select(
          ($payload.landed | any(.id == $card.key))
          or (($card.pr_url? != null) and ($payload.landed | any(.pr_url? == $card.pr_url)))
          or (($card.subject? != null) and ($payload.landed | any(
            (.subject? != null)
            and (.subject.artifact == $card.subject.artifact)
            and ((.subject.version | version_parts) >= ($card.subject.version | version_parts)))))
        )
      | .key
  ' "$data") || return 1
  while IFS= read -r key; do
    [ -n "$key" ] || continue
    if grep -Fxq -- "$key" <<< "$landed_keys" && ! grep -Fxq -- "held"$'\t'"$key" "$verdicts"; then
      reason='structured subject already landed'
    else
      reason=$(awk -F'\t' -v key="$key" '$1 == "drop" && $2 == key { print $3; exit }' "$verdicts")
    fi
    [ -n "$reason" ] || continue
    printf 'dropped-landed-card: %s (%s)\n' "$key" "$reason" >&2
    drop=$drop$key$'\n'
  done < <(jq -r '.captains_call[].key' "$data")
  tmp=$(printf '%s' "$drop" | jq -R -s 'split("\n") | map(select(length > 0))') || return 1
  owners=$(jq -R -s 'split("\n") | map(split("\t") | select(.[0] == "owner") | {key:.[1], value:.[2]})
    | from_entries' "$verdicts") || return 1
  rechecks=$(jq -R -s 'split("\n") | map(split("\t") | select(.[0] == "recheck") | {key:.[1], value:.[2]})
    | from_entries' "$verdicts") || return 1
  briefs=$(stored_briefs "$verdicts") || return 1
  replies=$(stored_replies) || return 1
  jq --argjson dropped "$tmp" --argjson briefs "$briefs" --argjson owners "$owners" \
    --argjson replies "$replies" --argjson rechecks "$rechecks" "$CARD_IDS_JQ"'
    .captains_call = [
      .captains_call[]
      | . as $card
      | select(($dropped | index($card.key)) == null)
      | del(.owner, .replies, .recheck)
      | if $rechecks[.key] != null then .recheck = $rechecks[.key] else . end
      | if $owners[.key] != null then .owner = $owners[.key] else . end
      | ([card_ids[] | $replies[.] // empty] | add // [] | sort_by(.at)) as $said
      | if ($said | length) > 0 then .replies = $said else . end
      | if .type == "decision" and ($briefs[.key] != null)
        then .brief = $briefs[.key]
          | .options = .brief.options
          | if .brief.after != null then .recommend_value = .brief.recommend_value else . end
        else . end
      # The write-up supplies the before and after boxes it carries.
      | if .type == "decision" and .brief.today != null then .today = .brief.today else . end
      | if .type == "decision" and .brief.after != null then .after = .brief.after else . end
      | if .type == "decision" and (.brief != null)
        then
          # The write-up owns the recommendation, so its text, the rec marker
          # on an option and the after box can never name different answers.
          (.brief.recommend_value) as $rec
          | if $rec == null then del(.recommend_value)
            elif .recommend_value != $rec
            then ._rec_conflict = "card \(.key) has recommend_value \(.recommend_value // "missing") but its write-up recommends \($rec)"
            else . end
        else . end
      | if .type == "decision"
        then
          .recommend_value as $rec
          | .options |= sort_by(.value != $rec)
        else . end
      | if .type == "decision"
        then .allow_freeform = true | .options += [{
          value: "reconcile",
          label: "Reconcile",
          hint: "Re-check the latest state, then close this with evidence or keep it open with a note"
        }]
        else . end
    ]' "$data" > "$dest" || return 1
  conflicts=$(jq -r '[.captains_call[]._rec_conflict // empty] | join("; ")' "$dest") || return 1
  if [ -n "$conflicts" ]; then
    rm -f -- "$dest"
    fail "$conflicts"
  fi
}

# The OWNER column bin/fm-procevent.sh already publishes: live, none,
# orphaned, or uncertain. Empty means the source is not registered at all.
source_owner() {  # <source-id>
  "$SCRIPT_DIR/fm-procevent.sh" list 2>/dev/null \
    | awk -v id="$1" 'NR > 1 && $1 == id { print $3 }'
}

# A replacement listener is started detached, so it claims the source shortly
# after reconcile returns. Wait for that claim rather than reporting the race.
await_source_owner() {  # <source-id>
  local owner deadline=$((SECONDS + 5))
  while [ "$SECONDS" -le "$deadline" ]; do
    owner=$(source_owner "$1")
    [ "$owner" != live ] || { printf '%s\n' "$owner"; return 0; }
    sleep 0.1
  done
  printf '%s\n' "${owner:-none}"
}

# The page's open-task count, or null when it cannot be made. Never the
# composer's: every home left out of it is named.
open_task_count() {
  local count
  if ! count=$(FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-fleet-snapshot.sh" --open-tasks 2>/dev/null) \
    || ! printf '%s' "$count" | jq -ce 'select(.schema == "fm-open-tasks.v1")'; then
    printf 'coverage-unknown: open task count unavailable\n' >&2
    printf 'null\n'
    return 0
  fi
  printf '%s' "$count" | jq -r '.unread[] | "uncounted: \(.id) (\(.reason))"' >&2
}

command_build() {
  local data='' asked=0 arg board json tmp sid extracted effective owner version pre_reopen_owner
  local cards url rc verdicts
  for arg in "$@"; do
    case "$arg" in
      --asked) asked=1 ;;
      -*) usage >&2; exit 2 ;;
      *) [ -z "$data" ] || { usage >&2; exit 2; }; data=$arg ;;
    esac
  done
  [ -n "$data" ] || { usage >&2; exit 2; }
  command -v jq >/dev/null 2>&1 || fail "jq is required"
  [ -f "$data" ] || fail "board data does not exist: $data"
  jq empty "$data" 2>/dev/null || fail "board data is not valid JSON: $data"
  validate_payload "$data" || fail "board data does not satisfy $BOARD_SCHEMA: $data"
  [ -f "$TEMPLATE" ] && [ ! -L "$TEMPLATE" ] || fail "board template is missing: $TEMPLATE"
  [ "$(grep -cxF "$PLACEHOLDER" "$TEMPLATE")" -eq 1 ] \
    || fail "board template does not carry exactly one data slot: $TEMPLATE"

  effective=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-bearings-payload.XXXXXX") \
    || fail "cannot stage the board payload"
  verdicts=$effective.homes
  check_homes "$data" "$verdicts" || { rm -f -- "$effective" "$verdicts"; fail "cannot check the cards against every home"; }
  if ! effective_payload "$data" "$effective" "$verdicts"; then
    rm -f -- "$effective" "$verdicts"
    fail "cannot reconcile the board payload against landed work"
  fi
  if [ -z "$HELD_PAYLOAD" ]; then
    check_coverage "$effective" "$verdicts" \
      || { rm -f -- "$effective" "$verdicts"; fail "cannot check that every open call has a card"; }
  fi
  rm -f -- "$verdicts"
  local missing
  if ! missing=$(missing_before_after "$effective"); then
    rm -f -- "$effective"
    fail "cannot check the decision cards: $data"
  fi
  if [ -n "$missing" ]; then
    rm -f -- "$effective"
    fail "${missing//$'\n'/; }"
  fi
  tailnet_ports "$effective" || { rm -f -- "$effective"; fail "cannot read the board's local addresses"; }
  local open_tasks
  open_tasks=$(open_task_count)
  json=$(jq -c --argjson tailnet "$TAILNET" --argjson open "$open_tasks" "$CARD_IDS_JQ"'
    ([.captains_call[] | card_ids] + [.charted[] | select(.kind != "warning") | [.id]]) as $shown
    | del(.tailnet, .charted_more)
    | .open_tasks = ($open | if . == null then . else
        .unlisted = (reduce $shown[] as $ids ([.homes[].queued[]];
            (map(IN($ids[])) | index(true)) as $i
            | if $i == null then . else del(.[$i]) end) | length) end)
    | if $tailnet == {} then . else .tailnet = $tailnet end' \
    "$effective") || { rm -f -- "$effective"; fail "cannot compact the board data"; }
  cards=$(jq '.captains_call | length' "$effective") || { rm -f -- "$effective"; fail "cannot count the cards"; }
  rm -f -- "$effective"
  # `<` never appears in JSON syntax outside strings, so escaping every
  # occurrence keeps the payload valid JSON while making </script> inert.
  json=${json//</\\u003c}

  board=$(board_path)
  (umask 077; mkdir -p "${board%/*}") || fail "cannot create ${board%/*}"
  tmp=$(umask 077; mktemp "${board%/*}/.board.XXXXXX") || fail "cannot stage the board"
  if ! BOARD_JSON="$json" perl -pe "s/^\\Q$PLACEHOLDER\\E\$/\$ENV{BOARD_JSON}/" "$TEMPLATE" > "$tmp"; then
    rm -f -- "$tmp"
    fail "cannot inject the board data"
  fi
  if grep -qxF "$PLACEHOLDER" "$tmp"; then
    rm -f -- "$tmp"
    fail "the board data slot survived injection"
  fi
  # Round-trip the injected payload back out of the built page, so a board that
  # would fail to parse in the browser fails here instead.
  extracted=$(sed -n '/<script id="bearings-data" type="application\/json">/,/<\/script>/p' "$tmp" \
    | sed '1d;$d')
  if ! printf '%s\n' "$extracted" | jq -e --arg schema "$BOARD_SCHEMA" '.schema == $schema' >/dev/null 2>&1; then
    rm -f -- "$tmp"
    fail "the built board does not carry a readable $BOARD_SCHEMA payload"
  fi
  if [ -n "$HELD_PAYLOAD" ] \
    && ! { [ "$HELD_PAYLOAD" -ef "$PAYLOAD_KEPT" ] && [ "$HELD_BOARD" -ef "$board" ]; }; then
    rm -f -- "$tmp"
    printf 'board: %s (replaced during the refresh, left unchanged)\n' "$board"
    return 0
  fi
  if ! { chmod 0600 "$tmp" && mv -f -- "$tmp" "$board"; }; then
    rm -f -- "$tmp"
    fail "cannot publish the board"
  fi
  if [ -n "$HELD_PAYLOAD" ]; then
    printf 'board: %s\n' "$board"
    return 0
  fi
  { tmp=$(umask 077; mkdir -p "$STATE" && mktemp "$STATE/.board-payload.XXXXXX") \
    && cp -- "$data" "$tmp" && mv -f -- "$tmp" "$PAYLOAD_KEPT"; } \
    || fail "cannot keep the board data for a refresh"
  printf 'board: %s\n' "$board"
  prune_replies "$extracted"

  command -v lavish-axi >/dev/null 2>&1 || fail "lavish-axi is not installed"
  sid=$("$SCRIPT_DIR/fm-procevent-lavish.sh" source-id "$board") \
    || fail "cannot derive the board source id"
  BOARD_SESSION_REOPENED=0
  if [ "$asked" = 1 ]; then
    pre_reopen_owner=$(source_owner "$sid")
    establish_board_session "$board"
    if [ "$BOARD_SESSION_REOPENED" = 1 ]; then
      "$SCRIPT_DIR/fm-procevent-lavish.sh" retire "$board" >/dev/null \
        || fail "cannot retire the pre-reopen source generation (observed owner: ${pre_reopen_owner:-none})"
    fi
    if ! url=$(lavish_session_listed_open "$(board_realpath "$board")"); then
      version=$(lavish-axi --version 2>/dev/null | tr -d '[:space:]')
      fail "the board Lavish session is not listed open immediately before arming (lavish-axi ${version:-version-unknown}); refusing to arm a poll on observed state not-open"
    fi
  else
    rc=0
    url=$(lavish_session_listed_open "$(board_realpath "$board")") || rc=$?
    [ "$rc" -ne 2 ] || fail "cannot read the Lavish session listing"
    if [ "$rc" -ne 0 ]; then
      printf 'session: closed, not reopened\n'
      pinned_row "$cards" 0 ''
      return 0
    fi
    printf 'session: live\n'
  fi
  printf 'served: %s\n' "$board"

  "$SCRIPT_DIR/fm-captain-hold.sh" bind "$sid" >/dev/null \
    || fail "cannot bind the board source to the keyed-answer intake"
  printf 'bound: %s\n' "$sid"

  owner=$(source_owner "$sid")
  if [ "$BOARD_SESSION_REOPENED" = 1 ]; then
    "$SCRIPT_DIR/fm-procevent-lavish.sh" arm "$board" >/dev/null \
      || fail "cannot arm a fresh board source after reopening"
    printf 'armed: %s\n' "$sid"
    owner=$(source_owner "$sid")
  elif [ -n "$owner" ]; then
    printf 'already-armed: %s\n' "$sid"
  else
    "$SCRIPT_DIR/fm-procevent-lavish.sh" arm "$board" >/dev/null \
      || fail "cannot arm the board as a process-event source"
    printf 'armed: %s\n' "$sid"
    owner=$(source_owner "$sid")
  fi
  # Registered is not listening. A board whose source has no live owner gets a
  # replacement started now rather than at the next supervision cycle, which is
  # what keeps a rebuilt board from sitting silent behind `already-armed`.
  if [ "$owner" != live ]; then
    "$SCRIPT_DIR/fm-procevent.sh" reconcile >/dev/null 2>&1 || true
    # Reconcile skips while another run is under way, so ask for this one too.
    "$SCRIPT_DIR/fm-procevent.sh" ensure-listening "$sid" >/dev/null 2>&1 || true
    owner=$(await_source_owner "$sid")
    if [ "$owner" != live ]; then
      fail "source $sid is not listening after reconcile (observed owner: ${owner:-none})"
    fi
    printf 'listening: live\n'
  fi
  pinned_row "$cards" "$asked" "$url"
}

command_refresh() {
  local board
  [ "$#" -eq 0 ] || { usage >&2; exit 2; }
  board=$(board_path)
  [ -f "$PAYLOAD_KEPT" ] && [ -f "$board" ] || return 0
  HELD_PAYLOAD=$PAYLOAD_KEPT.held.$$
  HELD_BOARD=$board.held.$$
  trap 'rm -f -- "$HELD_PAYLOAD" "$HELD_BOARD"' EXIT
  { ln -- "$PAYLOAD_KEPT" "$HELD_PAYLOAD" && ln -- "$board" "$HELD_BOARD"; } \
    || fail "cannot hold the board for a refresh"
  command_build "$HELD_PAYLOAD"
}

case "${1-}" in
  build) shift; command_build "$@" ;;
  refresh) shift; command_refresh "$@" ;;
  path) board_path ;;
  -h|--help|help) usage ;;
  *) usage >&2; exit 2 ;;
esac
