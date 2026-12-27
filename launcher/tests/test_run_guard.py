import pathlib
import re
import subprocess
import tempfile
import time
import unittest

RUN_PATH = pathlib.Path(__file__).with_name('run.sh')
if not RUN_PATH.is_file():
    RUN_PATH = pathlib.Path(__file__).resolve().parents[1] / 'run.sh'
RUN = RUN_PATH.read_text(encoding='utf-8')
MATCH = re.search(r'^drm_master\(\) \{\n.*?^\}', RUN, re.M | re.S)
assert MATCH, 'production drm_master function missing'
GUARD = MATCH.group(0)


class DrmGuardTests(unittest.TestCase):
    def check_master(self, rows, pid, expected):
        with tempfile.TemporaryDirectory() as tmp:
            clients = pathlib.Path(tmp, 'clients')
            if rows is not None:
                clients.write_text('command pid dev master a uid magic\n' + rows)
            proc = subprocess.run(['sh', '-c', GUARD + '\ndrm_master "$1" "$2"',
                                   'test', str(pid), str(clients)], check=False)
            self.assertEqual(proc.returncode == 0, expected)

    def test_native_master_launcher_open_only(self):
        self.check_master('SogouE1 652 0 y y 0 0\nqmlscene 1623 0 n y 0 0\n', 1623, False)

    def test_launcher_master(self):
        self.check_master('qmlscene 1623 0 y y 0 0\n', 1623, True)

    def test_pid_is_exact(self):
        self.check_master('qmlscene 11623 0 y y 0 0\n', 1623, False)

    def test_missing_table_fails_closed(self):
        self.check_master(None, 1623, False)

    def test_empty_table(self):
        self.check_master('', 1623, False)


# --- P1-3 equivalent hardening ---------------------------------------------
# The review of P1-3 ("move network bring-up into the boot hook") produced a
# different fix: a UI crash must not leave the session without upkeep.  These
# tests run the *real* watchdog_loop / bt_handover_guard text sliced out of
# run.sh under stubs, with the tick shortened through the same knobs an
# operator has, so the round accounting is checked rather than eyeballed.
WD_MATCH = re.search(r'^watchdog_loop\(\) \{\n.*?^\}', RUN, re.M | re.S)
assert WD_MATCH, 'production watchdog_loop function missing'
WATCHDOG = WD_MATCH.group(0)

HG_MATCH = re.search(r'^bt_handover_guard\(\) \{\n.*?^\}', RUN, re.M | re.S)
assert HG_MATCH, 'production bt_handover_guard function missing'
HANDOVER = HG_MATCH.group(0)

CLEANUP_MATCH = re.search(r'^cleanup_ui\(\) \{\n.*?^\}', RUN, re.M | re.S)
assert CLEANUP_MATCH, 'production cleanup_ui function missing'
CLEANUP = CLEANUP_MATCH.group(0)

CANCEL_MATCH = re.search(r'^bt_bootstrap_cancel\(\) \{\n.*?^\}', RUN, re.M | re.S)
assert CANCEL_MATCH, 'production bt_bootstrap_cancel function missing'
CANCEL = CANCEL_MATCH.group(0)

ENSURE_BT_MATCH = re.search(r'^ensure_bt\(\) \{\n.*?^\}', RUN, re.M | re.S)
assert ENSURE_BT_MATCH, 'production ensure_bt function missing'
ENSURE_BT = ENSURE_BT_MATCH.group(0)


class WatchdogTests(unittest.TestCase):
    def run_loop(self, alive_rounds, tail, net_ready, net_hold='0'):
        """Run watchdog_loop with stubs.  `kill -0 "$QPID"` is intercepted so the
        fake UI dies after `alive_rounds` rounds without any real timing, and the
        round budget is returned as a dict of per-action call counts."""
        with tempfile.TemporaryDirectory() as tmp:
            alive = pathlib.Path(tmp, 'alive')
            trace = pathlib.Path(tmp, 'trace')
            alive.write_text('')
            if net_ready:
                pathlib.Path(tmp, 'ready').write_text('')
            script = '\n'.join([
                'QPID=4242',
                'ALIVE=%s' % alive,
                'LOG=%s' % pathlib.Path(tmp, 'log'),
                'TRACE=%s' % trace,
                'READY=%s' % pathlib.Path(tmp, 'ready'),
                'E1_KEEP_GAP=0',
                # tail=None leaves E1_KEEP_TAIL unset so the loop's own shipped
                # default is what the assertion measures.
                '' if tail is None else 'E1_KEEP_TAIL=%s' % tail,
                # The counter lives in a file, not a variable, because the net
                # stub runs as a background child of this shell.
                'N=%s' % pathlib.Path(tmp, 'rounds'),
                'echo 0 > "$N"',
                'kill() {',
                '  if [ "$1" = -0 ] && [ "$2" = "$QPID" ]; then',
                '    [ -e "$ALIVE" ]',
                '  else',
                '    command kill "$@"',
                '  fi',
                '}',
                'bump() { v=$(cat "$N"); v=$((v + 1)); echo "$v" > "$N"; }',
                'ensure_bt() { echo bt >>"$TRACE"; }',
                'ensure_adb() { echo adb >>"$TRACE"; }',
                # The fake UI dies from trim_logs, not from ensure_bt: trim_logs
                # runs on every round in both branches, so a mutation that moves
                # ensure_bt -- the thing these tests are about -- cannot also
                # disarm the death trigger and turn the loop infinite.
                'trim_logs() { echo trim >>"$TRACE"; bump; '
                '[ "$(cat "$N")" -ge %s ] && rm -f "$ALIVE"; }' % alive_rounds,
                'net_ready() { [ -e "$READY" ]; }',
                'ensure_net() { echo net >>"$TRACE"; sleep %s; '
                'echo net-done >>"$TRACE"; }' % net_hold,
                WATCHDOG,
                'watchdog_loop',
                'wait',
            ])
            subprocess.run(['sh', '-c', script], check=False, timeout=25)
            rows = []
            if trace.is_file():
                rows = trace.read_text().split()
            return {k: rows.count(k) for k in ('bt', 'adb', 'trim', 'net', 'net-done')}

    def test_bt_upkeep_while_ui_is_alive(self):
        # Two rounds with the UI up must both touch Bluetooth.
        counts = self.run_loop(alive_rounds=2, tail=0, net_ready=True)
        self.assertEqual(counts['bt'], 2)

    def test_net_reasserted_every_round(self):
        counts = self.run_loop(alive_rounds=0, tail=3, net_ready=False)
        self.assertGreaterEqual(counts['net'], 1,
                                'watchdog never re-checks the network')

    def test_only_one_ensure_net_in_flight(self):
        # net_ready stays false and the stub blocks for a second while the loop
        # ticks instantly, so a missing single-instance guard shows up as two or
        # more spawns -- i.e. two dhcpcd clients racing for one lease.
        counts = self.run_loop(alive_rounds=0, tail=3, net_ready=False, net_hold='2')
        self.assertEqual(counts['net'], 1)

    def test_tail_is_bounded_and_stops_touching_bt(self):
        # UI dies after 2 rounds.  With tail=2 the loop owes exactly two more
        # rounds, and none of them may call ensure_bt: after the handover the
        # native app owns the H5 UART, and ensure_bt would power-cycle the chip
        # and re-attach it under the app.
        counts = self.run_loop(alive_rounds=2, tail=2, net_ready=True)
        self.assertEqual(counts['bt'], 2)
        self.assertEqual(counts['adb'], 4)
        self.assertEqual(counts['trim'], 4)

    def test_tail_zero_reproduces_the_old_exit(self):
        # The escape hatch behaves like the pre-change loop, so an operator can
        # restore the old lifetime without rolling the file back.
        counts = self.run_loop(alive_rounds=2, tail=0, net_ready=True)
        self.assertEqual(counts['bt'], 2)
        self.assertEqual(counts['adb'], 2)

    def test_loop_exits_by_itself(self):
        # run_loop returns only after watchdog_loop did; reaching the assertion at
        # all proves the tail budget terminates the loop instead of leaking a
        # keeper that outlives the native app.
        counts = self.run_loop(alive_rounds=1, tail=2, net_ready=True)
        self.assertEqual(counts['bt'], 1)

    def test_shipped_default_tail_is_two_rounds(self):
        # Without the knob the hardening has to actually happen: the old loop
        # stopped on the round the UI died, so this is the one number that decides
        # whether a crash leaves any upkeep behind.
        counts = self.run_loop(alive_rounds=2, tail=None, net_ready=True)
        self.assertEqual(counts['bt'], 2)
        self.assertEqual(counts['adb'], 4)

    def test_non_numeric_tail_falls_back_to_the_default(self):
        counts = self.run_loop(alive_rounds=2, tail='abc', net_ready=True)
        self.assertEqual(counts['adb'], 4)


class HandoverGuardTests(unittest.TestCase):
    def run_guard(self, hci_present, rounds=None, gap='0', skip=False):
        with tempfile.TemporaryDirectory() as tmp:
            web = pathlib.Path(tmp, 'web')
            web.mkdir()
            stub = web / 'bt-up.sh'
            counter = pathlib.Path(tmp, 'count')
            stub.write_text(
                '#!/bin/sh\n'
                'f="%s/count"\n'
                'n=$(cat "$f" 2>/dev/null || echo 0)\n'
                'n=$((n + 1))\n'
                'echo "$n" > "$f"\n'
                'echo "stub round $n"\n' % tmp)
            stub.chmod(0o755)
            hci = pathlib.Path(tmp, 'hci0')
            if hci_present:
                hci.write_text('')
            env = {'WEB': str(web), 'LOG': str(pathlib.Path(tmp, 'log')),
                   'E1_BT_GUARD_GAP': gap, 'E1_BT_HCI_NODE': str(hci)}
            if rounds is not None:
                env['E1_BT_GUARD_ROUNDS'] = rounds
            if skip:
                env['E1_SKIP_BT_GUARD'] = '1'
            script = '\n'.join([HANDOVER, 'bt_handover_guard', 'i=0'])
            proc = subprocess.run(['sh', '-c', 'env %s sh -c %s' % (
                ' '.join('%s=%s' % (k, _q(v)) for k, v in env.items()), _q(script))],
                check=False, timeout=60)
            self.assertEqual(proc.returncode, 0)
            # The guard is detached (setsid) so it cannot be waited on.  It now
            # logs "handover guard complete" when its loop finishes; waiting for
            # that marker is deterministic under load, where counter-quiescence
            # raced with slow child startup / slow rounds and truncated counts.
            if skip:
                time.sleep(1.0)
                return _read_count(counter)
            logf = pathlib.Path(tmp, 'log')
            deadline = time.time() + 25
            done = False
            while time.time() < deadline:
                try:
                    if 'handover guard complete' in logf.read_text():
                        done = True
                        break
                except OSError:
                    pass
                time.sleep(0.05)
            self.assertTrue(done, 'detached guard never reported completion')
            return _read_count(counter)

    def test_first_two_rounds_are_unconditional(self):
        # A healthy adapter at round 3 must not cut the recovery window short:
        # the vendor's own re-init is still running during rounds 1-2.
        self.assertEqual(self.run_guard(hci_present=True), 2)

    def test_missing_adapter_is_repaired_beyond_40s(self):
        # The P2-5 finding: the old guard stopped after 2 rounds (40 s).  With
        # hci0 never appearing the guard now keeps going for the full budget.
        self.assertEqual(self.run_guard(hci_present=False, rounds='9'), 9)

    def test_rounds_default_covers_three_minutes(self):
        # P2-5: the fixed 2 rounds / 40 s window ended before a slow vendor
        # re-init gave up.  The budget is now 9 x 20 s, and the default has to be
        # the number the comment promises.
        self.assertEqual(self.run_guard(hci_present=False), 9)

    def test_garbage_rounds_falls_back_to_the_default(self):
        self.assertEqual(self.run_guard(hci_present=False, rounds='abc'), 9)

    def test_zero_rounds_disarms_the_repair(self):
        self.assertEqual(self.run_guard(hci_present=False, rounds='0'), 0)

    def test_skip_flag_leaves_the_stack_alone(self):
        # A QA run must be able to disarm the guard entirely.
        self.assertEqual(self.run_guard(hci_present=False, skip=True), 0)

    def test_guard_is_still_detached_and_self_limiting(self):
        self.assertIn('setsid', HANDOVER)
        self.assertNotIn('while [ "$i" -le 2 ]', HANDOVER)


class CleanupKeeperTests(unittest.TestCase):
    def test_cleanup_leaves_watchdog_tail_alive(self):
        with tempfile.TemporaryDirectory() as tmp:
            trace = pathlib.Path(tmp, 'trace')
            rt = pathlib.Path(tmp, 'rt')
            script = '\n'.join([
                'QPID=', 'UI_UP=0',
                'RT=%s' % rt,
                'LOG=%s' % pathlib.Path(tmp, 'log'),
                'TRACE=%s' % trace,
                'bt_handover_guard() { echo guard >>"$TRACE"; }',
                CLEANUP,
                'sleep 5 & KEEP_PID=$!',
                'cleanup_ui',
                'kill -0 "$KEEP_PID" 2>/dev/null && echo alive >>"$TRACE" || echo dead >>"$TRACE"',
                'kill "$KEEP_PID" 2>/dev/null || :',
                'wait "$KEEP_PID" 2>/dev/null || :',
            ])
            subprocess.run(['sh', '-c', script], check=False, timeout=15)
            rows = trace.read_text().split() if trace.is_file() else []
            self.assertIn('alive', rows)
            self.assertNotIn('dead', rows)


class BootstrapOwnershipTests(unittest.TestCase):
    def test_cleanup_cancels_owned_children_without_global_kill(self):
        with tempfile.TemporaryDirectory() as tmp:
            trace = pathlib.Path(tmp, 'trace')
            rt = pathlib.Path(tmp, 'rt')
            script = '\n'.join([
                'LOG=%s' % pathlib.Path(tmp, 'log'),
                'TRACE=%s' % trace,
                'RT=%s' % rt,
                'QPID=', 'UI_UP=0',
                'bt_handover_guard() { echo guard >>"$TRACE"; }',
                CANCEL, CLEANUP,
                'sleep 5 & BT_BOOT_PID=$!',
                'sleep 5 & ATTACH_PID=$!',
                'sleep 5 & BYSTANDER=$!',
                'BOOT=$BT_BOOT_PID; ATT=$ATTACH_PID',
                'cleanup_ui',
                'kill -0 "$BOOT" 2>/dev/null && echo boot-alive >>"$TRACE" || echo boot-dead >>"$TRACE"',
                'kill -0 "$ATT" 2>/dev/null && echo attach-alive >>"$TRACE" || echo attach-dead >>"$TRACE"',
                'kill -0 "$BYSTANDER" 2>/dev/null && echo bystander-alive >>"$TRACE" || echo bystander-dead >>"$TRACE"',
                'kill "$BYSTANDER" 2>/dev/null || :',
            ])
            subprocess.run(['sh', '-c', script], check=False, timeout=15)
            rows = trace.read_text().split() if trace.is_file() else []
            self.assertIn('boot-dead', rows)
            self.assertIn('attach-dead', rows)
            self.assertIn('bystander-alive', rows)
            self.assertNotIn('guard', rows)

    def test_ensure_bt_retry_kills_only_own_attach(self):
        with tempfile.TemporaryDirectory() as tmp:
            trace = pathlib.Path(tmp, 'trace')
            bindir = pathlib.Path(tmp, 'bin')
            bindir.mkdir()
            ssd = bindir / 'start-stop-daemon'
            ssd.write_text('#!/bin/sh\nexit 0\n')
            ssd.chmod(0o755)
            script = '\n'.join([
                'LOG=%s' % pathlib.Path(tmp, 'log'),
                'TRACE=%s' % trace,
                'HCI_NODE=%s' % pathlib.Path(tmp, 'no-hci0'),
                'PATH=%s:$PATH' % bindir,
                'ATTACH_PID=', 'n=0',
                'bt_up() { :; }',
                'bt_ldisc() { :; }',
                'bt_power_cycle() { :; }',
                'hciconfig() { :; }',
                'pidof() { return 1; }',
                'bluetoothctl() { :; }',
                'bt_attach() { n=$((n + 1)); [ "$n" -ge 2 ]; }',
                ENSURE_BT,
                'sleep 30 & ATTACH_PID=$!',
                'ATT=$ATTACH_PID',
                'sleep 30 & BYSTANDER=$!',
                'ensure_bt',
                'kill -0 "$ATT" 2>/dev/null && echo attach-alive >>"$TRACE" || echo attach-dead >>"$TRACE"',
                'kill -0 "$BYSTANDER" 2>/dev/null && echo bystander-alive >>"$TRACE" || echo bystander-dead >>"$TRACE"',
                'kill "$BYSTANDER" 2>/dev/null || :',
            ])
            subprocess.run(['sh', '-c', script], check=False, timeout=15)
            rows = trace.read_text().split() if trace.is_file() else []
            self.assertIn('attach-dead', rows)
            self.assertIn('bystander-alive', rows)

    def test_ui_up_only_after_drm_master(self):
        drm_at = RUN.index('DRM master confirmed')
        self.assertNotIn('UI_UP=1', RUN[:drm_at])
        self.assertIn('UI_UP=1', RUN[drm_at:drm_at + 200])
        self.assertNotIn('pidof rtk_hciattach', RUN)
        self.assertIn('BT_BOOT_PID=$!', RUN)


class HardeningStructureTests(unittest.TestCase):
    """Cheap wiring checks: the behavioural tests above prove what the loop
    does, these prove nothing quietly moved out from under them."""

    def test_keeper_is_still_tracked_for_cleanup(self):
        self.assertRegex(RUN, r'watchdog_loop >/dev/null 2>&1 &\nKEEP_PID=\$!')

    def test_cleanup_does_not_kill_keeper_tail(self):
        self.assertNotIn('kill "$KEEP_PID"', CLEANUP)
        self.assertNotIn('wait "$KEEP_PID"', CLEANUP)

    def test_handover_guard_still_runs_only_after_a_real_ui(self):
        self.assertRegex(RUN, r'\[ "\$\{UI_UP:-0\}" = 1 \] && bt_handover_guard')

    def test_initial_network_bootstrap_is_untouched(self):
        # The hardening adds a re-check; it must not replace the one-shot bring-up
        # that runs in parallel with the UI so the screen never waits on WiFi.
        self.assertIn('\nensure_net >>"$LOG" 2>&1 &\n', RUN)

    def test_watchdog_declared_before_use(self):
        self.assertLess(RUN.index('watchdog_loop() {'), RUN.index('watchdog_loop >/dev/null'))


def _q(value):
    return "'" + str(value).replace("'", "'\\''") + "'"


def _read_count(path):
    try:
        return int(path.read_text().strip())
    except (OSError, ValueError):
        return 0


if __name__ == '__main__':
    unittest.main(verbosity=2)
