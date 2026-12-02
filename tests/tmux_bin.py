#!/usr/bin/env python3
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

"""The tmux tmm runs is the one named by --tmux or TMM_TMUX.

The named binary is a wrapper that logs each call and then runs the real
tmux, so the log shows whether tmm used it: for a snapshot, and for the
sidebar, whose control client must go through it too. --tmux wins over
TMM_TMUX, an empty TMM_TMUX is no choice at all, and a path that does not
exist is reported by name rather than as a crash, in both the snapshot and
the sidebar.

Only disposable tmux sockets and files under /tmp are mutated.
"""
import fcntl
import os
from pathlib import Path
import pty
import select
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
from screen import Screen  # noqa: E402

ROWS, COLS = 40, 70
ROOT = Path(__file__).resolve().parents[1]
BINARY = ROOT / 'zig-out/bin/tmm'
TMUX = shutil.which('tmux') or 'tmux'


def spawn(argv, env=None):
    pid, fd = pty.fork()
    if pid == 0:
        os.environ['TERM'] = 'xterm-256color'
        os.environ.pop('TMUX', None)
        os.environ.pop('TMM_TMUX', None)
        os.environ.update(env or {})
        os.execvp(argv[0], argv)
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack('HHHH', ROWS, COLS, 0, 0))
    return pid, fd


def dump(socket, args=(), env=None):
    full = dict(os.environ)
    full.pop('TMUX', None)
    full.pop('TMM_TMUX', None)
    full.update(env or {})
    return subprocess.run([str(BINARY), '-S', socket, *args, '--dump'],
                          capture_output=True, text=True, timeout=20, env=full)


def stop(pid):
    for sig in (signal.SIGTERM, signal.SIGKILL):
        try:
            os.kill(pid, sig)
        except ProcessLookupError:
            break
        time.sleep(0.1)
    try:
        os.waitpid(pid, os.WNOHANG)
    except ChildProcessError:
        pass


def main():
    if not BINARY.exists():
        raise SystemExit('build first: zig build')
    failures = []
    with tempfile.TemporaryDirectory(prefix='tmm-bin-', dir='/tmp') as root:
        socket = os.path.join(root, 'socket')
        log = os.path.join(root, 'calls')
        wrapper = os.path.join(root, 'chosen-tmux')
        missing = os.path.join(root, 'missing', 'tmux')
        with open(wrapper, 'w') as f:
            f.write('#!/bin/sh\nprintf "%%s\\n" "$*" >> %s\nexec %s "$@"\n' % (log, TMUX))
        os.chmod(wrapper, 0o755)

        def calls():
            try:
                return open(log).read().splitlines()
            except FileNotFoundError:
                return []

        def forget():
            if os.path.exists(log):
                os.remove(log)

        subprocess.run([TMUX, '-S', socket, '-f', '/dev/null', 'new-session', '-d',
                        '-s', 'chosen', '-x', '80', '-y', '24'], capture_output=True, timeout=5)
        try:
            for label, args, env in (
                ('--tmux', ['--tmux', wrapper], None),
                ('TMM_TMUX', [], {'TMM_TMUX': wrapper}),
                ('--tmux over a wrong TMM_TMUX', ['--tmux', wrapper], {'TMM_TMUX': missing}),
            ):
                forget()
                result = dump(socket, args, env)
                if result.returncode != 0 or '"name": "chosen"' not in result.stdout:
                    failures.append('%s: the snapshot did not list the session: %r %r'
                                    % (label, result.returncode, result.stderr[-300:]))
                if not any('list-sessions' in c for c in calls()):
                    failures.append('%s: the chosen tmux was not run: %r' % (label, calls()))

            forget()
            result = dump(socket, env={'TMM_TMUX': ''})
            if result.returncode != 0 or '"name": "chosen"' not in result.stdout:
                failures.append('an empty TMM_TMUX was not ignored: %r' % result.stderr[-300:])
            if calls():
                failures.append('an empty TMM_TMUX ran the wrapper: %r' % calls())

            result = dump(socket, ['--tmux', missing])
            expected = 'tmm: cannot run %s: not found' % missing
            if result.returncode != 1 or expected not in result.stderr:
                failures.append('a missing tmux was not reported by name: %r %r'
                                % (result.returncode, result.stderr[-300:]))
            if 'Threaded.zig' in result.stderr or 'error:' in result.stderr:
                failures.append('a missing tmux printed a return trace: %r' % result.stderr[-300:])

            # The sidebar, with a display attached, through the wrapper.
            forget()
            client = spawn([TMUX, '-S', socket, 'attach', '-t', 'chosen'])
            ui, fd = spawn([str(BINARY), '-S', socket, '--tmux', wrapper])
            display = Screen(ROWS, COLS)

            def pump(duration):
                until_ = time.monotonic() + duration
                while time.monotonic() < until_:
                    fds = [fd] + ([client[1]] if client else [])
                    for ready in select.select(fds, [], [], 0.02)[0]:
                        try:
                            data = os.read(ready, 1 << 16)
                        except OSError:
                            continue
                        if ready != fd:
                            continue
                        display.feed(data)
                        if b'\x1b[c' in data or b'\x1b[0c' in data:
                            os.write(fd, b'\x1b[?1;2c')
                        if b'\x1b[5n' in data:
                            os.write(fd, b'\x1b[0n')

            def until(predicate, limit=10):
                deadline = time.monotonic() + limit
                while time.monotonic() < deadline:
                    pump(0.05)
                    if predicate():
                        return True
                return False

            def shows(text):
                return any(text in line for line in display.lines())

            try:
                if not until(lambda: shows('chosen')):
                    failures.append('the sidebar did not show the session: %r' % display.lines())
                if not until(lambda: any('-C attach' in c for c in calls())):
                    failures.append('the control client did not use the chosen tmux: %r' % calls())
            finally:
                stop(ui)
                stop(client[0])
                os.close(fd)
                os.close(client[1])

            # The sidebar names a missing tmux too.
            client = None
            ui, fd = spawn([str(BINARY), '-S', socket, '--tmux', missing])
            display = Screen(ROWS, COLS)
            try:
                if not until(lambda: shows('Cannot run') and shows('not found')):
                    failures.append('the sidebar did not name the missing tmux: %r' % display.lines())
            finally:
                stop(ui)
                os.close(fd)
        finally:
            subprocess.run([TMUX, '-S', socket, 'kill-server'], capture_output=True, timeout=10)

    if failures:
        for f in failures:
            print('FAIL: %s' % f, file=sys.stderr)
        raise SystemExit(1)
    print('ok: tmm runs the tmux named by --tmux or TMM_TMUX, and names one it cannot find')


if __name__ == '__main__':
    main()
