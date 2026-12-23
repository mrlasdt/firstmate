#!/usr/bin/env bash
# fm-test-slot-lib.sh - the single owner of how firstmate's own test and lint
# entry points share the host's test slots.
#
# Sourced, never executed. A host may carry a machine-wide limiter named
# `test-slot` that lets only a few test, lint or build runs execute at once
# (`test-slot <command> [args...]`, `test-slot --status`). An entry point calls
# the function below once, after it has handled its inspection modes and usage
# errors and before it starts work:
#
#   fm_test_slot_enter <script> [args...]   # the script's own path and arguments
#
# It returns at once, leaving the run as it is, when any of these holds:
#   - no test-slot, or no perl, is on PATH
#   - CI or GITHUB_ACTIONS is true
#   - AGENTIC_TEST_SLOT_HELD is set: the run is already inside a slot, so a run
#     that starts another never waits on itself
#   - FM_TEST_SEAM=1: the run was started by a firstmate test (tests/lib.sh), so
#     it belongs to that run, and a single test file run by hand stays free
# Otherwise it replaces this process with `test-slot` running the same script,
# arguments and bash. test-slot says on stderr when it has to wait, so a waiting
# run is not mistaken for a hung one.
#
# test-slot signals only its direct command, so the slotted run sits under a
# small perl supervisor. On INT, TERM or HUP the supervisor signals the run and
# all its descendants, sends TERM to survivors after one second and KILL after
# five, and only then lets the slot go. It exits with the run's own status, or
# 128+<signal> when the signal ended the run. A process that has both left the
# run's process tree and outlived its parent for more than a second before the
# interrupt is not found.
set -u

# shellcheck disable=SC2016 # Perl, not the shell, expands these.
FM_TEST_SLOT_SUPERVISOR='
  use strict;
  use warnings;
  use POSIX qw(WNOHANG);
  use Time::HiRes qw(time);
  my %number = (HUP => 1, INT => 2, TERM => 15);
  my $got = "";
  for my $name (keys %number) {
    # A signal already ignored on entry stays ignored, here and in the run.
    $SIG{$name} = sub { $got ||= $name } unless ($SIG{$name} || "") eq "IGNORE";
  }
  my $root = fork;
  die "fm-test-slot: fork: $!\n" unless defined $root;
  if (!$root) { exec @ARGV or exit 127 }

  my %tree = ($root => 1);
  my $status;
  # Pids are remembered as they appear, because an orphan loses its parent.
  sub scan {
    my %kids;
    for (`ps -axo pid=,ppid=`) { push @{ $kids{$2} }, $1 if /(\d+)\s+(\d+)/ }
    my @queue = keys %tree;
    while (@queue) {
      for my $kid (@{ $kids{ shift @queue } || [] }) {
        push @queue, $kid unless $tree{$kid}++;
      }
    }
  }
  sub live { grep { $_ == $root ? !defined $status : kill(0, $_) } keys %tree }
  sub reap { $status = $? if !defined $status && waitpid($root, WNOHANG) == $root }

  my $next_scan = 0;
  while (!$got) {
    reap();
    if (defined $status) {
      my $signal = $status & 127;
      exit($status >> 8) unless $signal;
      my ($name) = grep { $number{$_} == $signal } keys %number;
      exit(128 + $signal) unless $name;
      $got = $name;
      last;
    }
    if (time >= $next_scan) { scan(); $next_scan = time + 1 }
    select undef, undef, undef, 0.05;
  }

  scan();
  kill $got, live();
  my ($term_at, $kill_at) = (time + 1, time + 5);
  my $termed = 0;
  while (1) {
    reap();
    scan();
    my @left = live();
    last unless @left;
    if (time >= $kill_at) { kill "KILL", @left }
    elsif (!$termed && time >= $term_at) { kill "TERM", @left; $termed = 1 }
    select undef, undef, undef, 0.05;
  }
  exit(($status & 127) ? 128 + $number{$got} : $status >> 8);
'

fm_test_slot_enter() {  # <script> [args...]
  if [ "${FM_TEST_SLOT_RUN:-}" = 1 ]; then
    # This process is test-slot's command: put the run under the supervisor.
    unset FM_TEST_SLOT_RUN
    exec perl -e "$FM_TEST_SLOT_SUPERVISOR" -- "$BASH" "$@"
  fi
  [ -z "${AGENTIC_TEST_SLOT_HELD:-}" ] || return 0
  [ "${CI:-}" != true ] && [ "${GITHUB_ACTIONS:-}" != true ] || return 0
  [ "${FM_TEST_SEAM:-}" != 1 ] || return 0
  command -v test-slot >/dev/null 2>&1 && command -v perl >/dev/null 2>&1 || return 0
  export FM_TEST_SLOT_RUN=1
  exec test-slot "$BASH" "$@"
}
