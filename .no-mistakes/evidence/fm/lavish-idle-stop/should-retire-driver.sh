#!/usr/bin/env bash
# Drives the real `fm-procevent-lavish.sh should-retire` against disposable state (no runners).
R={run-worktree}
umask 022
T=$(cd "$(mktemp -d /private/tmp/sr.XXXXXX)" && pwd -P); H=$T/home; mkdir -p $H/state $H/data $H/config $H/.lavish $T/bin $T/ls
printf '#!/usr/bin/env bash\ncase "${1-}" in --version) echo 0.1.80;; reply) ;; poll) sleep 30;; esac\n' > $T/bin/lavish-axi; chmod +x $T/bin/lavish-axi
export PATH=$T/bin:$PATH LAVISH_AXI_STATE_DIR=$T/ls FM_HOME=$H
mk() { echo "<h1>$1</h1>" > $T/$1.html; }
pages="plain board heldjson heldsent heldbody fresh reconn"
for p in $pages; do mk $p; done
cp $T/board.html $H/.lavish/bearings-board.html
perl -MJSON::PP -MCwd=realpath -e '
 my ($f,$h,@p)=@ARGV; my %s; my $i=1;
 for my $n (@p){ my $r = $n eq "board" ? realpath("$h/.lavish/bearings-board.html") : realpath($n); my $sid=sprintf("%016x",$i++); $s{$sid}={file=>$r,url=>"http://127.0.0.1:1/session/$sid"}; }
 open F,">$f"; print F encode_json({sessions=>\%s}); ' $T/ls/state.json $H $(for p in $pages; do echo $T/$p.html; done)
# make board path the bearings board
for p in $pages; do
  if [ $p = board ]; then art=$H/.lavish/bearings-board.html; else art=$T/$p.html; fi
  id=$($R/bin/fm-procevent-lavish.sh source-id $art)
  $R/bin/fm-procevent.sh register lavish $id -- $R/bin/fm-procevent-lavish.sh poll $(realpath $art) >/dev/null 2>&1 || echo "register fail $p"
  echo $id > $T/$p.id
  mkdir -p $H/state/procevent-inbox; chmod 700 $H/state/procevent-inbox
  r=$H/state/procevent-inbox/$id.1.result
  if [ $p = reconn ]; then printf 'session:\n  file: %s\n  status: feedback\n' $art > $r; else printf 'session:\n  file: %s\n  status: browser_disconnected\n' $art > $r; fi
  printf 'lavish\n' > $H/state/procevent-inbox/$id.1.adapter; chmod 600 $r $H/state/procevent-inbox/$id.1.adapter
done
sleep 1
now=$(( $(date +%s) ))
sr() { # name offset
  FM_LAVISH_IDLE_NOW_EPOCH=$((now+$2)) $R/bin/fm-procevent-lavish.sh should-retire $(cat $T/$1.id) >/dev/null 2>&1; rc=$?; echo "$1 +${2}s => should-retire rc=$rc ($([ $rc = 0 ] && echo RETIRE || echo KEEP))"; }
echo "--- no holds, closed ~0s"; sr plain 0
echo "--- no holds, 86399s after capture-ish"; sr plain 86350
echo "--- 1 day + 5s"; for p in plain board fresh reconn; do sr $p 86405; done
# holds
t() { FM_HOME=$H $R/bin/fm-tasks-axi.sh "$@" >/dev/null 2>&1 || echo "tasks-axi $* failed"; }
mkdir -p $H/data/captain-briefs
t add h-json --title "hold json" --kind captain; t hold h-json --kind captain --reason need
cat > $H/data/captain-briefs/h-json.json <<EOF
{"schema":"fm-captain-brief.v1","question":"Q?","why_it_matters":"w","background":"Please review $T/heldjson.html","options":[{"value":"a","label":"A","consequence":"c"}],"recommend_value":"a","recommend_reason":"r"}
EOF
t add h-sent --title "hold sentence" --kind captain; t hold h-sent --kind captain --reason need
cat > $H/data/captain-briefs/h-sent.json <<EOF
{"schema":"fm-captain-brief.v1","question":"Q?","why_it_matters":"w","background":"See $T/heldsent.html.","options":[{"value":"a","label":"A","consequence":"c"}],"recommend_value":"a","recommend_reason":"r"}
EOF
t add h-body --title "hold body" --kind captain --body "Review session 0000000000000005"; t hold h-body --kind captain --reason need
echo "--- with 3 open captain holds, +1d5s"
for p in plain heldjson heldsent heldbody; do sr $p 86405; done
echo "--- non-captain / done hold does not protect: close h-sent"
t done h-sent; sr heldsent 86405
echo $T
