import pathlib
import re
import subprocess
import tempfile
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


if __name__ == '__main__':
    unittest.main(verbosity=2)
