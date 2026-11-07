"""Dummy-lock behavioral regressions; no native/device/ordinary guard execution."""
import json
from contextlib import contextmanager
from pathlib import Path
import signal
import subprocess
import tempfile
import time
import unittest

SOURCE = Path(__file__).with_name('hold-background-upload-physical-window.sh')

class HolderTest(unittest.TestCase):
    @contextmanager
    def holder(self):
        with tempfile.TemporaryDirectory(prefix='baton-holder-dummy-') as directory:
            root = Path(directory).resolve()
            script = root / 'ios/scripts/holder.sh'
            script.parent.mkdir(parents=True)
            (root / 'scripts').mkdir()
            window = root / 'window'
            window.mkdir(mode=0o700)
            # Only the private test copy shortens clocks. Production has no override.
            text = SOURCE.read_text().replace('acceptance_seconds=900', 'acceptance_seconds=1')
            text = text.replace('planning_seconds=1200', 'planning_seconds=2')
            text = text.replace('sleep 1', 'sleep 0.02')
            script.write_text(text)
            script.chmod(0o700)
            (root / 'scripts/gate-lock.sh').write_text('''
GATE_LOCK="$window/gate-record"
GATE_LOCK_HELD=1
gate_lock_acquire(){ printf '%s\n' "$$" > "$GATE_LOCK"; printf held > "$window/gate-dummy"; }
gate_lock_release(){ : > "$GATE_LOCK"; GATE_LOCK_HELD=""; printf released > "$window/gate-dummy"; }
''')
            (root / 'scripts/probe-lib.sh').write_text('''
PROBE_LOCK="$window/probe-record"
PROBE_LOCK_HELD=1
probe_lock_acquire(){ mkdir "$PROBE_LOCK"; printf '%s\n' "$$" > "$PROBE_LOCK/owner"; printf held > "$window/probe-dummy"; }
probe_lock_release(){ rm "$PROBE_LOCK/owner"; rmdir "$PROBE_LOCK"; PROBE_LOCK_HELD=0; printf released > "$window/probe-dummy"; }
''')
            marker = window / 'restore-complete'
            def wait_file(path):
                end = time.monotonic() + 5
                while not path.exists() and time.monotonic() < end:
                    time.sleep(.02)
                self.assertTrue(path.exists(), str(path.name))
            with (root / 'private.log').open('wb') as log:
                child = subprocess.Popen([str(script), '--coordinated-go', 'TBX-8680', str(window)],
                    stdout=log, stderr=log)
                try:
                    wait_file(window / 'acquired.json')
                    yield window, child, wait_file
                finally:
                    # Unblock only our dummy holder through its existing restore
                    # confirmation, then reap the original direct child.
                    if child.poll() is None:
                        marker.write_text(f'restored-and-owned-cleanup-verified:{child.pid}\n')
                        marker.chmod(0o600)
                        child.wait(timeout=5)

    def test_expiry_interruption_and_unqualified_release_keep_custody(self):
        with self.holder() as (window, child, wait_file):
            marker = window / 'restore-complete'
            pid = json.loads((window / 'acquired.json').read_text())['holderPID']
            self.assertEqual(pid, child.pid)
            wait_file(window / 'acceptance-stopped.json')
            wait_file(window / 'expired.json')
            child.send_signal(signal.SIGTERM)  # Exact original direct test child.
            time.sleep(.1)
            self.assertIsNone(child.poll())
            for name in ('gate-dummy', 'probe-dummy'):
                self.assertEqual((window / name).read_text(), 'held')
            # Mere existence, foreign PID and broad readability cannot release.
            marker.write_text('restored-and-owned-cleanup-verified:0\n')
            marker.chmod(0o600)
            time.sleep(.1)
            self.assertIsNone(child.poll())
            marker.write_text(f'restored-and-owned-cleanup-verified:{pid}\n')
            marker.chmod(0o644)
            time.sleep(.1)
            self.assertIsNone(child.poll())
            for name in ('gate-dummy', 'probe-dummy'):
                self.assertEqual((window / name).read_text(), 'held')
            marker.chmod(0o600)
            self.assertEqual(child.wait(timeout=5), 0)
            for name in ('gate-dummy', 'probe-dummy'):
                self.assertEqual((window / name).read_text(), 'released')
            self.assertTrue(json.loads((window / 'released.json').read_text())['ownedCleanupConfirmed'])

    def test_confirmed_no_admission_abort_releases_without_false_restore(self):
        with self.holder() as (window, child, wait_file):
            marker = window / 'pre-install-abort-complete'
            marker.write_text(f'no-device-admission-and-owned-cleanup-verified:{child.pid}\n')
            marker.chmod(0o600)
            try:
                result = child.wait(timeout=1)
            except subprocess.TimeoutExpired:
                self.fail('confirmed zero-admission abort retained the holder')
            self.assertEqual(result, 0)
            receipt = json.loads((window / 'released.json').read_text())
            self.assertTrue(receipt['releasedBeforeDeviceAdmission'])
            self.assertFalse(receipt['releasedAfterRestoreSignal'])
            self.assertTrue(receipt['ownedCleanupConfirmed'])

    def test_abort_refuses_unqualified_confirmation_and_started_admission(self):
        with self.holder() as (window, child, wait_file):
            marker = window / 'pre-install-abort-complete'
            marker.write_text('no-device-admission-and-owned-cleanup-verified:0\n')
            marker.chmod(0o600)
            time.sleep(.15)
            self.assertIsNone(child.poll())
            marker.write_text(f'no-device-admission-and-owned-cleanup-verified:{child.pid}\n')
            marker.chmod(0o644)
            time.sleep(.15)
            self.assertIsNone(child.poll())
            (window / 'device-admission-started').write_text('started\n')
            marker.chmod(0o600)
            time.sleep(.15)
            self.assertIsNone(child.poll())
            for name in ('gate-dummy', 'probe-dummy'):
                self.assertEqual((window / name).read_text(), 'held')
            # The original restoration path must still finish an admitted run.
            restore = window / 'restore-complete'
            restore.write_text(f'restored-and-owned-cleanup-verified:{child.pid}\n')
            restore.chmod(0o600)
            self.assertEqual(child.wait(timeout=5), 0)
            receipt = json.loads((window / 'released.json').read_text())
            self.assertTrue(receipt['releasedAfterRestoreSignal'])

    def test_abort_refuses_symlink_confirmation(self):
        with self.holder() as (window, child, wait_file):
            target = window / 'confirmation'
            target.write_text(f'no-device-admission-and-owned-cleanup-verified:{child.pid}\n')
            target.chmod(0o600)
            (window / 'pre-install-abort-complete').symlink_to(target)
            time.sleep(.15)
            self.assertIsNone(child.poll())
            self.assertEqual((window / 'probe-dummy').read_text(), 'held')

    def test_abort_refuses_existing_admission_receipt(self):
        with self.holder() as (window, child, wait_file):
            # Even a dangling admission path must fail closed.
            (window / 'admission.json').symlink_to(window / 'missing')
            marker = window / 'pre-install-abort-complete'
            marker.write_text(f'no-device-admission-and-owned-cleanup-verified:{child.pid}\n')
            marker.chmod(0o600)
            time.sleep(.15)
            self.assertIsNone(child.poll())
            self.assertEqual((window / 'probe-dummy').read_text(), 'held')

if __name__ == '__main__':
    unittest.main()
