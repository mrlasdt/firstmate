#!/usr/bin/env bash
set -u
ROOT=$PWD
T=$(mktemp -d "${TMPDIR:-/tmp}/lrp-live.XXXXXX")
export LAVISH_AXI_STATE_DIR=$T/ls FM_PROCEVENT_CLAIM_ROOT=$T/claims FM_HOME=$T/home
mkdir -p $LAVISH_AXI_STATE_DIR $FM_HOME/state/procevent-inbox $T/bin
BOARD=$T/board.html; echo '<h1>b</h1>' > $BOARD; echo 'Replying on the page.' > $T/reply.md
cat > $T/bin/lavish-axi <<SH
#!/usr/bin/env bash
echo "\$*" >> $T/lavish.log
case "\$1" in --version) echo lavish-axi 0.1.80;; reply) echo "replied: ok";; poll) printf 'session:\n  status: ended\n  session_ended: true\n';; *) exit 1;; esac
SH
chmod +x $T/bin/lavish-axi; export PATH=$T/bin:$PATH
perl -MJSON::PP -MCwd=realpath -MDigest::SHA=sha256_hex -e '
 my($p,$a)=@ARGV; my $r=realpath($a); my $k=substr(sha256_hex($r),0,16);
 open my $o,">",$p; print $o encode_json({sessions=>{$k=>{key=>$k,file=>$r,status=>"open",url=>"http://127.0.0.1:14387/session/0123456789abcdef"}}})' $LAVISH_AXI_STATE_DIR/state.json $BOARD
ID=$($ROOT/bin/fm-procevent-lavish.sh source-id $BOARD)
seed(){ cp $ROOT/tests/lavish-reply-on-page/fixtures/$3 $FM_HOME/state/procevent-inbox/$ID.$2.result; chmod 600 $FM_HOME/state/procevent-inbox/$ID.$2.result; echo lavish > $FM_HOME/state/procevent-inbox/$ID.$2.adapter; }
run(){ echo "\$ $*"; "$@"; echo "[exit=$?]"; echo; }
echo "== S1: firstmate-owned page; captain message captured"; seed x 1 captain-message.result
run $ROOT/bin/fm-procevent.sh handled $ID 1
echo "== S2: documented route without --for prints one line, not usage"
run $ROOT/bin/fm-procevent-lavish.sh arm $BOARD --agent-reply-file $T/reply.md
echo "== S3: --no-reply escape removed"
run $ROOT/bin/fm-procevent.sh handled $ID 1 --no-reply "answered in terminal"
echo "== S4: reply without --for-result refused"
run $ROOT/bin/fm-procevent-lavish.sh reply $BOARD --agent-reply-file $T/reply.md
echo "== S5: reply on page for result 1, then handled closes"
run $ROOT/bin/fm-procevent-lavish.sh reply $BOARD --agent-reply-file $T/reply.md --for-result $ID 1
run $ROOT/bin/fm-procevent.sh handled $ID 1
echo "== S6: second note not covered by reply to first stays refused"
seed x 2 note-only.result; seed x 3 note-only.result
run $ROOT/bin/fm-procevent-lavish.sh reply $BOARD --agent-reply-file $T/reply.md --for-result $ID 2
run $ROOT/bin/fm-procevent.sh handled $ID 3
echo "== S7: feedback{text} live capture needs reply"; seed x 4 feedback-text.result
run $ROOT/bin/fm-procevent.sh handled $ID 4
echo "== S8: choice-only closes directly"; seed x 5 choice-only.result
run $ROOT/bin/fm-procevent.sh handled $ID 5
echo "== S9: unreadable adapter identity refuses"; seed x 6 captain-message.result; rm $FM_HOME/state/procevent-inbox/$ID.6.adapter
run $ROOT/bin/fm-procevent.sh handled $ID 6
echo "== S10: stuck result released after later ended capture"
seed x 7 captain-message.result
run $ROOT/bin/fm-procevent.sh handled $ID 7
sed 's/status: feedback/status: ended/; s/session_ended: false/session_ended: true/' $ROOT/tests/lavish-reply-on-page/fixtures/captain-message.result > $FM_HOME/state/procevent-inbox/$ID.8.result; chmod 600 $FM_HOME/state/procevent-inbox/$ID.8.result; echo lavish > $FM_HOME/state/procevent-inbox/$ID.8.adapter
run $ROOT/bin/fm-procevent.sh handled $ID 7
echo "== lavish-axi calls logged:"; cat $T/lavish.log
rm -rf $T
