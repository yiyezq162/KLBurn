#!/usr/bin/env python3
"""Confirmation behavior only; fake device names, never run fio or touch disks."""
import pathlib
import re
import unicodedata
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
SETUP = r'''
set -uo pipefail
source rootfs/opt/klburn/lib/core.sh
source rootfs/opt/klburn/lib/ui.sh
source rootfs/opt/klburn/lib/storage.sh
MAIN_LOG=/dev/null
DISK_CAND=(/dev/FAKE_TEST_ONLY)
DISK_INFO=('/dev/FAKE_TEST_ONLY|1G|Fixture|FAKE|1|sata|gpt')
DISK_EXCLUDED=()
DISK_SKIP_REASON=''
TERM=dumb
'''


def run(script, inputs=''):
    return subprocess.run(['bash', '-c', SETUP + script], cwd=ROOT,
                          input=inputs, text=True, capture_output=True, timeout=8)


def run_tty(script, inputs=''):
    """Run with stdout on a real PTY so the [[ -t 1 ]] screen-redraw path is taken."""
    import os
    import pty
    master, slave = pty.openpty()
    proc = subprocess.Popen(['bash', '-c', SETUP + script], cwd=ROOT,
                            stdin=slave, stdout=slave, stderr=slave,
                            close_fds=True)
    os.close(slave)
    try:
        os.write(master, inputs.encode())
        out = bytearray()
        while True:
            try:
                chunk = os.read(master, 65536)
            except OSError:
                break
            if not chunk:
                break
            out += chunk
        proc.wait(timeout=8)
    finally:
        os.close(master)
    return out.decode('utf-8', 'replace'), proc.returncode


def disk_fixture(count, rows=36, cols=114, excluded=0, lang="zh"):
    return f"""
ROWS={rows}; COLS={cols}; FBTERM_DISPLAY=1
KLBURN_LANG={lang}; KLB_DISK_CJK={int(lang == 'zh')}
DISK_CAND=(); DISK_INFO=()
for ((i=1; i<={count}; i++)); do
  printf -v dev '/dev/FAKE%03d' "$i"
  DISK_CAND+=("$dev")
  DISK_INFO+=("$dev|1T|Very long model 机械硬盘 ABCDEFGHIJK|FICT0123456789ABCDEF|1|sata|gpt")
done
for ((i=1; i<={excluded}; i++)); do
  DISK_EXCLUDED+=("/dev/skip$i|1G|Excluded|the KLBurn USB stick itself")
done
confirm_disk_write 4
"""


def frames(output):
    for frame in output.split('\x1b[H\x1b[J')[1:]:
        yield re.sub(r'\x1b\[[0-9;]*[Km]', '', frame).replace('\r\n', '\n')


class DiskConsoleTests(unittest.TestCase):
    def test_both_gates_fit_24_disks_in_36_rows(self):
        for cols, lang in ((114, 'zh'), (71, 'zh'), (80, 'en')):
            with self.subTest(cols=cols, lang=lang):
                out, rc = run_tty(disk_fixture(24, cols=cols, lang=lang), 'y\nyes\n')
                self.assertEqual(rc, 0, out)
                self.assertIn('\x1b[1;31m', out)
                first, final = frames(out)
                labels = (('警告：破坏性', '输入 y 或 yes 继续'), ('最终警告', '输入 y 或 yes 确认覆盖')) \
                    if lang == 'zh' else (('WARNING:', 'Type y or yes to continue'), ('FINAL WARNING', 'Type y or yes to ERASE'))
                for frame, (warning, prompt) in zip((first, final), labels):
                    self.assertIn(warning, frame)
                    self.assertIn(prompt, frame)
                    visible = frame.count('/dev/FAKE')
                    self.assertTrue(0 < visible < 24)
                    self.assertIn(f'另有 {24-visible} 块盘，按 [v]' if lang == 'zh'
                                  else f'{24-visible} more disks. Press [v]', frame)
                    if lang == "zh":
                        self.assertEqual(frame.count("\n"), 35, frame)
                        self.assertIn("\x1b[36;1H", frame)
                        lines = frame.replace("\x1b[36;1H", "\r").splitlines()
                    else:
                        before = frame[:frame.index('\n', frame.rindex(prompt))]
                        self.assertLess(before.count('\n') + 1, 36, frame)
                        lines = before.splitlines()
                    for line in lines:
                        width = sum(1 + (unicodedata.east_asian_width(ch) in 'WF') for ch in line)
                        self.assertLessEqual(width, cols, line)
                if lang == 'en':
                    self.assertTrue(out.isascii())

    def test_paging_returns_to_same_gate_and_shows_all_devices(self):
        out, rc = run_tty(disk_fixture(52, excluded=10), 'v\n\ny\nVv\nyes\n')
        self.assertEqual(rc, 0, out)
        first, a, b, again, final, c, d, last = frames(out)
        for left, right, before, after in ((a, b, first, again), (c, d, final, last)):
            self.assertIn('[1/2]', left)
            self.assertIn('[2/2]', right)
            self.assertIn('已排除', right)
            self.assertIn('/dev/skip10', right)
            self.assertEqual(re.findall(r'/dev/FAKE\d+', left + right),
                             [f'/dev/FAKE{i:03}' for i in range(1, 53)])
            self.assertEqual(before.split('\x1b[36;1H')[0], after.split('\x1b[36;1H')[0])
            for frame in (left, right, before, after):
                self.assertEqual(frame.count('\n'), 35, frame)
                self.assertIn('\x1b[36;1H', frame)

    def test_listing_never_authorizes_or_bypasses_either_gate(self):
        for keys in ('v\n\n', 'vqy\nn\n', 'y\nVq\n', 'vy\nyes\n'):
            with self.subTest(keys=keys):
                result = run(disk_fixture(24), keys)
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn('confirmed by operator', result.stdout)

    def test_viewing_does_not_restart_authorization_timeout(self):
        with tempfile.TemporaryDirectory() as tmp:
            clock = f"""
# Enter the viewer within budget, return after the original deadline.
date() {{
  if [[ "$1" == +%s ]]; then
    echo tick >> '{tmp}/ticks'
    if (( $(wc -l < '{tmp}/ticks') <= 3 )); then echo 100; else echo 105; fi
  else
    command date "$@"
  fi
}}
"""
            result = run(clock + disk_fixture(24), 'vqy\ny\n')
            self.assertIn('翻页', result.stdout)
            self.assertNotEqual(result.returncode, 0)
            self.assertNotIn('最终警告', result.stdout)

    def test_eight_disks_fit_default_view_without_pager(self):
        result = run(disk_fixture(8, rows=25, excluded=2).replace('ROWS=25', 'unset ROWS'), 'yes\ny\n')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn('[v]', result.stdout)
        self.assertEqual(result.stdout.count('/dev/FAKE'), 16)
        self.assertIn('已排除', result.stdout)

    def test_terminal_nonblocking_input_does_not_leak_to_parent(self):
        for terminal_rc in (0, 1, 124):
            with self.subTest(terminal_rc=terminal_rc):
                result = run(f'''
timeout() {{
  python3 -c 'import fcntl,os
flags = fcntl.fcntl(0, fcntl.F_GETFL)
if flags & os.O_ACCMODE == os.O_RDWR:
    print("framebuffer stdin writable")
fcntl.fcntl(0, fcntl.F_SETFL, flags | os.O_NONBLOCK)'
  return {terminal_rc}
}}
setterm() {{ :; }}
disk_confirm_console 2 || true
python3 -c 'import fcntl,os; assert not fcntl.fcntl(0,fcntl.F_GETFL)&os.O_NONBLOCK'
''')
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("framebuffer stdin writable", result.stdout)

    def test_both_languages_and_early_write_warning(self):
        result = run('KLB_DISK_CJK=1; confirm_disk_write 2', 'y\nyes\n')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.count('测试导致数据丢失，一切损失由测试者负责。'), 2)
        self.assertEqual(result.stdout.count('The test causes data loss.'), 2)
        self.assertIn('BEFORE the disk stress test.', result.stdout)
        self.assertIn('最终警告', result.stdout)

    def test_native_fallback_is_ascii_and_complete(self):
        result = run('confirm_disk_write 2', 'YES\ny\n')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(result.stdout.isascii())
        self.assertEqual(result.stdout.count('The test causes data loss.'), 2)
        self.assertIn('BEFORE the disk stress test.', result.stdout)

    def test_each_rejection_stops_without_authorization(self):
        for inputs in ('\n', 'n\n', 'yas\n', 'y\n\n', 'yes\nn\n', 'y\nye\n'):
            with self.subTest(inputs=inputs):
                result = run('KLB_DISK_CJK=1; confirm_disk_write 2', inputs)
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn('confirmed by operator', result.stdout)

    def test_both_gates_reject_internal_whitespace_and_outer_tabs(self):
        for invalid in ('y e s', 'ye\ts', '\ty', 'yes\t', ' \tYeS\t '):
            for gate, inputs in ((1, f'{invalid}\nyes\n'), (2, f'y\n{invalid}\n')):
                with self.subTest(invalid=invalid, gate=gate):
                    result = run(disk_fixture(1), inputs)
                    self.assertEqual(result.returncode, 1, result.stderr)
                    self.assertEqual('最终警告' in result.stdout, gate == 2)

    def test_both_gates_allow_outer_ascii_spaces_and_mixed_case(self):
        result = run(disk_fixture(1), '  YeS  \n Y \n')
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_timeout_at_either_gate_is_not_authorization(self):
        for gate in (1, 2):
            result = run(f'''
call=0
read_line_countdown() {{
  call=$((call+1))
  (( call != {gate} )) || return 1
  printf -v "$1" '%s' y
}}
KLB_DISK_CJK=1
confirm_disk_write 2
''')
            self.assertNotEqual(result.returncode, 0)
            self.assertNotIn('confirmed by operator', result.stdout)

    def test_no_candidates_never_prompts(self):
        result = run('DISK_CAND=(); KLB_DISK_CJK=1; confirm_disk_write 2')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, '')

    def test_final_gate_redraws_whole_screen_on_tty(self):
        """Step 2 must clear and reprint the H2+ top bar, not scroll step 1 off-screen."""
        out, rc = run_tty('KLB_DISK_CJK=1; confirm_disk_write 2', 'y\nyes\n')
        self.assertEqual(rc, 0, out)
        self.assertIn('最终警告', out)
        head, _, tail = out.rpartition('最终警告')
        self.assertIn('Type y or yes to continue', head)
        after_gate1 = head[head.rindex('Type y or yes to continue'):]
        self.assertIn('\x1b[H\x1b[J', after_gate1,
                      'final warning must start from a cleared screen (row 1)')

    def test_terminal_exit_alone_never_authorizes(self):
        for terminal_rc, receipt, expected in ((0, '', 1), (1, '', 1),
                                               (0, 'bad', 1), (124, 'confirmed', 1),
                                               (0, 'confirmed', 0)):
            with self.subTest(terminal_rc=terminal_rc, receipt=receipt):
                result = run(f'''
timeout() {{
  local session="${{@: -2:1}}"
  printf '%s\\n' '{receipt}' > "$session/result"
  return {terminal_rc}
}}
disk_confirm_console 2
''')
                self.assertEqual(result.returncode, expected, result.stderr)

    def test_child_only_records_completed_double_confirmation(self):
        for inputs, confirmed in (('y\nyes\n', True), ('yes\nno\n', False), ('\n', False)):
            with self.subTest(inputs=inputs), tempfile.TemporaryDirectory() as tmp:
                session = pathlib.Path(tmp)
                state = run('declare -p DISK_CAND DISK_INFO DISK_EXCLUDED MAIN_LOG').stdout
                (session / 'state').write_text(state, encoding='utf-8')
                helper = (ROOT / 'rootfs/opt/klburn/disk-confirm-console.sh').read_text()
                # Test-only path substitution; production helper and library behavior unchanged.
                helper = helper.replace('/opt/klburn', str(ROOT / 'rootfs/opt/klburn'))
                result = subprocess.run(['bash', '-c', helper, 'test-helper', tmp, '2'],
                                        input=inputs, text=True, capture_output=True, timeout=8)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual((session / 'result').exists(), confirmed)
                if confirmed:
                    self.assertEqual((session / 'result').read_text(), 'confirmed\n')
                else:
                    self.assertTrue((session / 'reason').read_text().strip())

    def test_terminal_exit_restores_original_no_blanking_policy(self):
        for terminal_rc, receipt in ((0, 'confirmed'), (0, ''), (1, ''), (124, 'confirmed')):
            with self.subTest(terminal_rc=terminal_rc, receipt=receipt):
                result = run(f'''
timeout() {{
  local session="${{@: -2:1}}"
  printf '%s\\n' '{receipt}' > "$session/result"
  printf 'TERMINAL_EXIT\\n'
  return {terminal_rc}
}}
setterm() {{ printf 'SETTERM %s\\n' "$*"; }}
disk_confirm_console 2 || true
''')
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn('SETTERM -blank 0 -powersave off', result.stdout)
                self.assertIn('SETTERM -cursor on', result.stdout)
                self.assertLess(result.stdout.index('TERMINAL_EXIT'),
                                result.stdout.index('SETTERM -blank 0 -powersave off'))


if __name__ == '__main__':
    outcome = unittest.TextTestRunner(verbosity=2).run(
        unittest.defaultTestLoader.loadTestsFromTestCase(DiskConsoleTests))
    failures = len(outcome.failures) + len(outcome.errors)
    print(f'通过 {outcome.testsRun - failures} 项，失败 {failures} 项')
    raise SystemExit(not outcome.wasSuccessful())
