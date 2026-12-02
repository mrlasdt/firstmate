# Old (a3d1cb33) vs new (f96ddfaf) fleet/bearings snapshot - live runs on disposable fixture homes

## Output identity (bearings --json --all-decisions byte compare; fleet --json and --contribution-input compared after jq -S because old code's key order already varies run to run)
rich bearings IDENTICAL (5152 bytes)
scaled bearings IDENTICAL (8022 bytes)
adversarial bearings IDENTICAL (3187 bytes)
adversarial(+secondmate edge history) bearings IDENTICAL (3187 bytes)
rich fleet semantically identical
rich contrib semantically identical
scaled fleet semantically identical
scaled contrib semantically identical
adversarial fleet semantically identical
adversarial contrib semantically identical
adversarial(+secondmate edge history) fleet semantically identical
adversarial(+secondmate edge history) contrib semantically identical

## Child processes per bearings run (shimmed common tools incl. jq)
rich old bearings_exec_count=489 jq=136
rich new bearings_exec_count=405 jq=60
scaled old bearings_exec_count=1957 jq=511
scaled new bearings_exec_count=1618 jq=173
adversarial old bearings_exec_count=552 jq=171
adversarial new bearings_exec_count=440 jq=68

## Timing: 20 tasks + 6 secondmates, ~120-line histories, interleaved, /usr/bin/time -p
old run1 real=10.62 user=10.54 sys=10.25 
new run1 real=5.64 user=6.49 sys=5.15 
old run2 real=13.63 user=11.02 sys=10.78 
new run2 real=6.56 user=6.68 sys=5.37 
old run3 real=11.94 user=10.68 sys=10.51 
new run3 real=5.91 user=6.55 sys=5.26 
old run4 real=12.43 user=10.78 sys=10.53 
new run4 real=6.65 user=6.66 sys=5.41 
old run5 real=10.45 user=10.37 sys=9.99 
new run5 real=5.25 user=6.36 sys=5.07 

## Fleet pane consumer (fleet_board.snapshot_decisions) on rich fixture
{"variant":"old","errors":[],"decision_rows":[{"owner":"mate","key":"mate-decision-race"}],"live_in_flight":3,"live_secondmates":2,"elapsed_s":4.8}
{"variant":"new","errors":[],"decision_rows":[{"owner":"mate","key":"mate-decision-race"}],"live_in_flight":3,"live_secondmates":2,"elapsed_s":3.81}

## Decision fold on adversarial history (unicode, glob, tabs, CRLF, no final newline)
en_US.UTF-8: old == new
C: old == new
