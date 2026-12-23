#!/usr/bin/env bash
# Keep private words and machine-built commit identities out of this repository.
# docs/configuration.md "Private words" owns the list format and what is and is
# not covered.
#
# Usage:
#   fm-privacy-check.sh pre-push <remote-name> <remote-url>
#       Git pre-push mode, with git's "<local-ref> <local-oid> <remote-ref>
#       <remote-oid>" lines on stdin. Scans what the push would publish: each
#       pushed ref name, an annotated tag's text, and for every commit that neither
#       the remote nor origin has yet (an origin that is a checkout on this
#       machine does not count) its author and committer, message, added file
#       names and added lines, including what a merge resolution adds. Exits 0
#       when nothing matches. Exits 1 naming each commit, file and line, never
#       the word. With no list on this machine it says so in one line and exits
#       0; a list that cannot be read, or a scan that fails, refuses the push.
#   fm-privacy-check.sh install <repo> [<source-repo>]
#       Write <repo>'s pre-push hook, which every worktree of it runs, and the
#       same hook in the no-mistakes gate repository <repo> names as a remote,
#       so the pipeline's own pushes are checked too. Records the list's path in
#       each as git config fm.privateWordsFile. A pre-push hook this script did
#       not write is left alone and reported, and nothing is written when
#       core.hooksPath points outside the repository's git directory. With
#       <source-repo> the list and checker are that repository's, and nothing
#       happens when it has no list.
#   fm-privacy-check.sh identity <repo> [<source-repo>]
#       Give <repo> a repository-local user.name and user.email where git has
#       none configured, so it never builds one from the machine's user and host
#       name, and replace both where the configured name or address holds a
#       listed word. The values are <source-repo>'s repository-local ones
#       (nothing happens when it has none), or without <source-repo> the
#       signed-in GitHub account's login and noreply address. Any other
#       configured identity is kept and global git config is never written.
#
# The list is git config fm.privateWordsFile, else private-words in this home's
# config directory (FM_CONFIG_OVERRIDE, else FM_HOME/config, else the config
# directory of the repository's main worktree).
set -u
unset CDPATH

SELF="$(cd "$(dirname "$0")" && pwd -P)/$(basename "$0")"
HOOK_MARKER='# fm-privacy-check hook: written by bin/fm-privacy-check.sh install'
REPORT_LIMIT=40

usage() {
  cat >&2 <<'EOF'
usage:
  fm-privacy-check.sh pre-push <remote-name> <remote-url>
  fm-privacy-check.sh install <repo> [<source-repo>]
  fm-privacy-check.sh identity <repo> [<source-repo>]
EOF
  exit 2
}

say() {
  printf 'privacy check: %s\n' "$1" >&2
}

refuse() {
  say "push refused: $1"
  exit 1
}

main_worktree() {  # <repo>
  git -C "$1" worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p'
}

home_list_path() {  # <repo>
  local config=${FM_CONFIG_OVERRIDE:-}
  [ -n "$config" ] || config="${FM_HOME:-$(main_worktree "$1")}/config"
  printf '%s/private-words\n' "$config"
}

list_path() {  # <repo>
  local recorded
  recorded=$(git -C "$1" config --type=path --get fm.privateWordsFile 2>/dev/null) || recorded=
  if [ -n "$recorded" ]; then
    printf '%s\n' "$recorded"
  else
    home_list_path "$1"
  fi
}

# Split the list into $TMP/subs (fixed substrings) and $TMP/words (one ERE that
# matches any whole-word term).
load_terms() {  # <list>
  local line words=''
  : >"$TMP/subs"
  : >"$TMP/words"
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    line=${line#"${line%%[![:space:]]*}"}
    line=${line%"${line##*[![:space:]]}"}
    case "$line" in
      '' | '#'*) ;;
      word:*)
        line=${line#word:}
        line=${line#"${line%%[![:space:]]*}"}
        [ -n "$line" ] || continue
        line=$(printf '%s' "$line" | sed 's/[][\.*^$+?(){}|]/\\&/g')
        words="${words:+$words|}$line"
        ;;
      *) printf '%s\n' "$line" >>"$TMP/subs" ;;
    esac
  done <"$1"
  [ -z "$words" ] || printf '(^|[^[:alnum:]_])(%s)($|[^[:alnum:]_])\n' "$words" >"$TMP/words"
}

# Print the numbers of the lines of <file> that hold a term.
matching_lines() {  # <file>
  local rc
  : >"$TMP/matches"
  if [ -s "$TMP/subs" ]; then
    LC_ALL=C grep -a -n -i -F -f "$TMP/subs" -- "$1" >>"$TMP/matches"
    rc=$?
    [ "$rc" -le 1 ] || return 1
  fi
  if [ -s "$TMP/words" ]; then
    LC_ALL=C grep -a -n -i -E -f "$TMP/words" -- "$1" >>"$TMP/matches"
    rc=$?
    [ "$rc" -le 1 ] || return 1
  fi
  cut -d: -f1 "$TMP/matches" | sort -un
}

# Every scanned item is one line of $TMP/text, described by the same line of
# $TMP/where as "<kind>\t<commit>\t<file>\t<line>".
add_item() {  # <kind> <commit> <file> <line> <text>
  printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" >>"$TMP/where"
  printf '%s\n' "$5" >>"$TMP/text"
}

log_commits() {  # <git log arguments...>
  git -c core.quotePath=false -c log.showRoot=true log --no-walk=unsorted --stdin --no-color --no-show-signature \
    --encoding=UTF-8 "$@" <"$TMP/commits"
}

scan_commits() {
  log_commits --format='%h%x09%an <%ae>%x09%cn <%ce>' >"$TMP/log" || return 1
  awk -F '\t' -v where="$TMP/where" -v text="$TMP/text" '{
    print "author\t" $1 "\t\t" >>where;    print $2 >>text
    print "committer\t" $1 "\t\t" >>where; print $3 >>text
  }' "$TMP/log" || return 1

  log_commits --format='%x01%h%n%B' >"$TMP/log" || return 1
  awk -v where="$TMP/where" -v text="$TMP/text" '
    /^\001/ { commit = substr($0, 2); line = 0; next }
    { line++; print "message\t" commit "\t\t" line >>where; print >>text }
  ' "$TMP/log" || return 1

  log_commits --format='%x01%h' --name-only --diff-filter=A --no-renames \
    --diff-merges=remerge >"$TMP/log" || return 1
  awk -v where="$TMP/where" -v text="$TMP/text" '
    /^\001/ { commit = substr($0, 2); next }
    length { print "name\t" commit "\t\t" >>where; print >>text }
  ' "$TMP/log" || return 1

  log_commits --format='%x01%h' -p --diff-merges=remerge --no-renames --no-ext-diff \
    --no-textconv --unified=0 --inter-hunk-context=0 --submodule=short --src-prefix=a/ --dst-prefix=b/ >"$TMP/log" || return 1
  LC_ALL=C awk -v where="$TMP/where" -v text="$TMP/text" '
    /^\001/ { commit = substr($0, 2); hunk = 0; next }
    /^diff --git / { hunk = 0; file = ""; next }
    !hunk && /^\+\+\+ / { file = substr($0, 5); sub(/^b\//, "", file); sub(/\t$/, "", file); next }
    /^@@ / { hunk = 1; match($0, / \+[0-9]+/); line = substr($0, RSTART + 2, RLENGTH - 2) + 0; next }
    hunk && /^\+/ {
      print "file\t" commit "\t" file "\t" line >>where
      print substr($0, 2) >>text
      line++
    }
  ' "$TMP/log" || return 1
}

report() {  # <hit-line-numbers-file>
  local total
  awk 'NR == FNR { hit[$1] = 1; next } FNR in hit' "$1" "$TMP/where" >"$TMP/found" || return 1
  cut -f3 "$TMP/found" >"$TMP/paths" || return 1
  matching_lines "$TMP/paths" >"$TMP/secret-paths" || return 1
  awk -F '\t' '
    FILENAME == ARGV[1] { secret[$1] = 1; next } # this file is often empty
    {
      file = (FNR in secret) ? "a file whose name holds a private word" : $3
      if ($1 == "ref") place = "the pushed branch or tag name"
      else if ($1 == "tag") place = "the pushed tag, line " $4
      else if ($1 == "author") place = "commit " $2 ": author name or address"
      else if ($1 == "committer") place = "commit " $2 ": committer name or address"
      else if ($1 == "message") place = "commit " $2 ": commit message line " $4
      else if ($1 == "name") place = "commit " $2 ": the name of an added file"
      else place = "commit " $2 ": " file " line " $4
      if (!seen[place]++) print "  " place
    }
  ' "$TMP/secret-paths" "$TMP/found" >"$TMP/places" || return 1
  total=$(($(wc -l <"$TMP/places")))
  say "push refused, it would publish a private word here:"
  head -n "$REPORT_LIMIT" "$TMP/places" >&2
  [ "$total" -le "$REPORT_LIMIT" ] || printf '  and %s more places\n' "$((total - REPORT_LIMIT))" >&2
  say "rewrite those commits (a later commit that removes the word is not enough), then push again"
}

pre_push() {  # <remote-name> <remote-url>
  local remote=$1 url=$2 list local_oid remote_ref remote_oid name line number r origin
  local -a tips=() known=()
  export GIT_NO_REPLACE_OBJECTS=1
  list=$(list_path .)
  if [ ! -e "$list" ]; then
    cat >/dev/null
    say "no private word list on this machine, so this push was not checked"
    return 0
  fi
  [ -f "$list" ] && [ -r "$list" ] || refuse "the private word list cannot be read"
  TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-privacy-check.XXXXXX") || refuse "no temporary directory"
  trap 'rm -rf "$TMP"' EXIT
  load_terms "$list" || refuse "the private word list cannot be read"
  if [ ! -s "$TMP/subs" ] && [ ! -s "$TMP/words" ]; then
    cat >/dev/null
    say "the private word list is empty, so this push was not checked"
    return 0
  fi

  : >"$TMP/where"
  : >"$TMP/text"
  while read -r _ local_oid remote_ref remote_oid; do
    [ -n "${remote_oid:-}" ] || continue
    case "$remote_oid" in
      *[!0]*)
        ! git cat-file -e "$remote_oid^{commit}" 2>/dev/null || known+=("$remote_oid")
        ;;
    esac
    case "$local_oid" in
      *[!0]*) ;;
      *) continue ;; # a deletion publishes nothing
    esac
    name=${remote_ref#refs/heads/}
    add_item ref '' '' '' "${name#refs/tags/}"
    if [ "$(git cat-file -t "$local_oid" 2>/dev/null)" = tag ]; then
      git cat-file tag "$local_oid" >"$TMP/log" || refuse "a pushed tag cannot be read"
      number=0
      while IFS= read -r line || [ -n "$line" ]; do
        number=$((number + 1))
        add_item tag '' '' "$number" "$line"
      done <"$TMP/log"
    fi
    ! git rev-parse --verify --quiet "$local_oid^{commit}" >/dev/null || tips+=("$local_oid")
  done

  if [ "${#tips[@]}" -gt 0 ]; then
    # Commits already on this remote, or on a published origin, are not published
    # by this push. An origin that is a checkout on this machine publishes nothing.
    origin=$(git remote get-url origin 2>/dev/null) || origin=
    [ -z "$origin" ] || [ -e "$origin/.git" ] || known+=(--remotes=origin)
    for r in $(git remote); do
      if [ "$r" = "$remote" ] || [ "$(git remote get-url "$r" 2>/dev/null)" = "$url" ] \
        || [ "$(git remote get-url --push "$r" 2>/dev/null)" = "$url" ]; then
        known+=("--remotes=$r")
      fi
    done
    git rev-list "${tips[@]}" --not ${known[@]+"${known[@]}"} >"$TMP/commits" \
      || refuse "the commits being pushed cannot be listed"
    if [ -s "$TMP/commits" ]; then
      scan_commits || refuse "the commits being pushed cannot be scanned"
    fi
  fi

  matching_lines "$TMP/text" >"$TMP/hits" || refuse "the scan failed"
  [ -s "$TMP/hits" ] || return 0
  report "$TMP/hits" || refuse "the scan found a private word and could not say where"
  return 1
}

quote_for_hook() {
  printf "'"
  printf '%s' "$1" | sed "s/'/'\\\\''/g"
  printf "'"
}

install_hook() {  # <repo> <script> <list>
  local repo=$1 script=$2 list=$3 common hooks hook tmp
  # The launch environment may point core.hooksPath at a per-task directory, so
  # ask for the repository's own.
  hooks=$(env -u GIT_CONFIG_COUNT -u GIT_CONFIG_PARAMETERS \
    git -C "$repo" rev-parse --path-format=absolute --git-path hooks) || return 1
  common=$(git -C "$repo" rev-parse --path-format=absolute --git-common-dir) || return 1
  case "$hooks" in
    "$common"/*) ;;
    *)
      say "core.hooksPath points $repo at $hooks, outside its git directory; nothing written"
      return 1
      ;;
  esac
  hook="$hooks/pre-push"
  if [ -e "$hook" ] && ! grep -qxF "$HOOK_MARKER" "$hook"; then
    say "$hook already exists and was not written by this check; left unchanged"
    return 1
  fi
  git -C "$repo" config fm.privateWordsFile "$list" || return 1
  mkdir -p "$hooks" || return 1
  tmp=$(mktemp "$hooks/pre-push.XXXXXX") || return 1
  if ! cat >"$tmp" <<EOF; then
#!/bin/sh
$HOOK_MARKER
script=$(quote_for_hook "$script")
if [ ! -x "\$script" ]; then
  echo 'privacy check: push refused, the checker is missing; run session start again' >&2
  exit 1
fi
exec "\$script" pre-push "\$@"
EOF
    rm -f "$tmp"
    return 1
  fi
  chmod 755 "$tmp" && mv -f "$tmp" "$hook"
}

install_hooks() {  # <repo> [<source-repo>]
  local repo=$1 source=${2:-} list script gate status=0
  git -C "$repo" rev-parse --git-dir >/dev/null || return 1
  if [ -n "$source" ]; then
    list=$(list_path "$source")
    [ -e "$list" ] || return 0
  else
    source=$repo
    list=$(home_list_path "$repo")
  fi
  case "$list" in
    /*) ;;
    *) list="$(pwd -P)/$list" ;;
  esac
  # The main worktree outlives the task and secondmate worktrees.
  script="$(main_worktree "$source")/bin/fm-privacy-check.sh"
  [ -x "$script" ] || script=$SELF
  install_hook "$repo" "$script" "$list" || status=1
  gate=$(git -C "$repo" remote get-url no-mistakes 2>/dev/null) || gate=
  if [ -n "$gate" ] && [ -d "$gate" ]; then
    install_hook "$gate" "$script" "$list" || status=1
  fi
  return "$status"
}

identity() {  # <repo> [<source-repo>]
  local repo=$1 source=${2:-} key value list account account_id login email=''
  local -a wanted=()
  git -C "$repo" rev-parse --git-dir >/dev/null 2>&1 || return 0
  for key in user.name user.email; do
    git -C "$repo" config --get "$key" >/dev/null || wanted+=("$key")
  done
  list=$(list_path "$repo")
  if [ -e "$list" ]; then
    TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-privacy-check.XXXXXX") || return 1
    trap 'rm -rf "$TMP"' EXIT
    for key in user.name user.email; do
      git -C "$repo" config --get "$key"
    done >"$TMP/text"
    if ! { [ -f "$list" ] && [ -r "$list" ] && load_terms "$list" &&
      matching_lines "$TMP/text" >"$TMP/hits"; }; then
      say "the private word list could not be checked, so no commit identity was set"
      return 1
    fi
    [ ! -s "$TMP/hits" ] || wanted=(user.name user.email)
  fi
  [ "${#wanted[@]}" -gt 0 ] || return 0
  if [ -z "$source" ]; then
    account=$(gh api user --jq '[(.id | tostring), .login] | join("\n")' 2>/dev/null) || account=
    { read -r account_id; read -r login; } <<<"$account"
    case "${account_id:-}" in '' | *[!0-9]*) account_id= ;; esac
    case "${login:-}" in '' | *[!A-Za-z0-9-]*) login= ;; esac
    if [ -z "$account_id" ] || [ -z "$login" ]; then
      say "the GitHub account could not be read, so no commit identity was set"
      return 1
    fi
    email="$account_id+$login@users.noreply.github.com"
  fi
  for key in "${wanted[@]}"; do
    if [ -n "$source" ]; then
      value=$(git -C "$source" config --local --get "$key" 2>/dev/null) || continue
    elif [ "$key" = user.name ]; then
      value=$login
    else
      value=$email
    fi
    git -C "$repo" config "$key" "$value" || return 1
  done
}

case "${1:-}" in
  pre-push)
    [ "$#" -eq 3 ] || usage
    pre_push "$2" "$3"
    ;;
  install)
    [ "$#" -eq 2 ] || [ "$#" -eq 3 ] || usage
    install_hooks "$2" "${3:-}"
    ;;
  identity)
    [ "$#" -eq 2 ] || [ "$#" -eq 3 ] || usage
    identity "$2" "${3:-}"
    ;;
  *) usage ;;
esac
