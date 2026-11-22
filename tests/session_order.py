#!/usr/bin/env python3
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

"""tmux's next and previous session keys follow the order tmm lists them in.

Only disposable tmux sockets, processes, and files under /tmp are mutated.

tmm publishes its order as the server option `@tmm_order`, and
contrib/session-order/tmm-step.sh, bound to `(` and `)` here as the README
there says, steps through it. The keys are pressed on the display's own
terminal, so tmux runs the binding as it would for a person. The arranged
order is chosen to differ from tmux's by-name order at every step, so a key
that fell back to tmux's order would land somewhere else. Once tmm quits the
option is gone and the same keys step as tmux does.
"""
import fcntl
import os
from pathlib import Path
import pty
import select
import struct
import subprocess
import sys
import tempfile
import termios
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
from screen import Screen  # noqa: E402

BINARY = Path(__file__).resolve().parents[1] / 'zig-out/bin/tmm'
ROWS, COLS = 40, 60
NAMES = ['alpha', 'bravo', 'charlie', 'delta']
STEP = Path(__file__).resolve().parents[1] / 'contrib/session-order/tmm-step.sh'


def main():
    with tempfile.TemporaryDirectory(prefix='tmm-order-', dir='/tmp') as root:
        socket = root + '/socket'
        children = []
        screen = Screen(ROWS, COLS)
        ui_fd = -1

        def tmux(*args):
            run = subprocess.run(['tmux', '-S', socket, *args],
                                 capture_output=True, timeout=5)
            if run.returncode:
                raise AssertionError((args, run.stderr.decode().strip()))
            return run.stdout.decode()

        def terminal(argv):
            pid, fd = pty.fork()
            if pid == 0:
                os.environ['TERM'] = 'xterm-256color'
                os.environ.pop('TMUX', None)
                os.execvp(argv[0], argv)
            fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack('HHHH', ROWS, COLS, 0, 0))
            children.append((pid, fd))
            return pid, fd

        def pump(duration=0.8):
            until = time.monotonic() + duration
            while time.monotonic() < until:
                ready, _, _ = select.select([fd for _, fd in children], [], [], 0.03)
                for fd in ready:
                    try:
                        data = os.read(fd, 65536)
                    except OSError:
                        continue
                    if fd != ui_fd:
                        continue
                    screen.feed(data)
                    if b'\x1b[c' in data or b'\x1b[0c' in data:
                        os.write(fd, b'\x1b[?1;2c')
                    if b'\x1b[5n' in data:
                        os.write(fd, b'\x1b[0n')

        def until(check, what, limit=8):
            deadline = time.monotonic() + limit
            while time.monotonic() < deadline:
                pump(0.05)
                if check():
                    return
            raise AssertionError((what, 'order', published(), 'on', session_of(client), screen.lines()))

        def published():
            return tmux('show-options', '-sqv', '@tmm_order').split()

        def ids(names):
            by_name = dict(line.split(' ', 1)[::-1] for line in
                           tmux('list-sessions', '-F', '#{session_id} #{session_name}').splitlines())
            return [by_name[n] for n in names]

        def session_of(client):
            for row in tmux('list-clients', '-F', '#{client_name}|#{session_name}').splitlines():
                name, _, session = row.partition('|')
                if name == client:
                    return session
            raise AssertionError(('client not attached', client))

        def row_of(label):
            for i, line in enumerate(screen.lines()):
                if label in line:
                    return i
            raise AssertionError(('row not on screen', label, screen.lines()))

        def press(key, expect):
            """The prefix and a key, typed on the display as a person would."""
            os.write(display_fd, b'\x02' + key)
            until(lambda: session_of(client) == expect, 'prefix %s to %s' % (key.decode(), expect))

        try:
            tmux('-f', '/dev/null', 'new-session', '-d', '-s', NAMES[0], '-c', root)
            for name in NAMES[1:]:
                tmux('new-session', '-d', '-s', name, '-c', root)
            for key, direction in ((')', 'next'), ('(', 'prev')):
                tmux('bind-key', key, 'run-shell', "%s %s '#{client_name}'" % (STEP, direction))
            _, display_fd = terminal(['tmux', '-S', socket, 'attach-session', '-t', NAMES[0]])
            deadline = time.monotonic() + 10
            while not tmux('list-clients', '-F', '#{client_name}').strip():
                assert time.monotonic() < deadline, 'the display never attached'
                pump(0.05)
            client = tmux('list-clients', '-F', '#{client_name}').strip()
            ui_pid, ui_fd = terminal([str(BINARY), '-S', socket, '--client', client])

            # At first the list is in the server's order, and so is the option.
            until(lambda: published() == ids(NAMES), 'the first order published')

            # Arrange alpha two places down: bravo, charlie, alpha, delta. By
            # name the step from alpha is bravo; arranged it is delta.
            arranged = ['bravo', 'charlie', 'alpha', 'delta']
            pump(0.3)
            row = row_of('1 alpha ')
            os.write(ui_fd, b'\x1b[<35;3;%dM' % (row + 1))
            pump(0.2)
            os.write(ui_fd, b'J')
            pump(0.3)
            os.write(ui_fd, b'J')
            until(lambda: published() == ids(arranged), 'the arranged order published')

            press(b')', 'delta')
            press(b')', 'bravo')    # round from the last to the first
            press(b')', 'charlie')
            press(b'(', 'bravo')
            press(b'(', 'delta')    # and back round from the first to the last
            press(b'(', 'alpha')

            # tmm quits and takes the option with it; the keys step by name.
            os.write(ui_fd, b'q')
            deadline = time.monotonic() + 10
            while os.waitpid(ui_pid, os.WNOHANG) == (0, 0):
                assert time.monotonic() < deadline, 'tmm did not quit'
                pump(0.05)
            children[:] = [(p, fd) for p, fd in children if p != ui_pid]
            ui_fd = -1
            assert published() == [], ('the order outlived tmm', published())
            press(b')', 'bravo')
            press(b'(', 'alpha')

            print('session_order: ok')
        finally:
            for pid, fd in children:
                try:
                    os.close(fd)
                except OSError:
                    pass
            subprocess.run(['tmux', '-S', socket, 'kill-server'], capture_output=True)
            for pid, _ in children:
                try:
                    os.waitpid(pid, 0)
                except ChildProcessError:
                    pass


if __name__ == '__main__':
    main()
