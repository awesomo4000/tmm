# Known issues

Problems seen but not yet explained. Each one says what was seen, what was
tried, and what would show more.

## A killed server is sometimes not reported, in integration.py on OpenBSD

Seen 12/02/2026, on an OpenBSD 8.0 arm64 VM: 2 of 40 runs of
`tests/integration.py` failed at "the lost server to be reported".

The test switches tmm to a second server by clicking it, kills that server
with `kill-server`, resizes the terminal, and waits up to 10 s for
`no server running`, `error connecting to` or `Server connection lost`. In
the failing runs none came, and the sidebar still listed the dead server's
session.

Not reproduced outside the full test:

- tmm on one server, killed and resized: 20 of 20 reported, within 0.1 s.
- The same with the click to switch servers first: 30 of 30 reported,
  within 0.16 s.
- 20 more full runs, set to record the thread wait channels and the process
  list on that failure: it did not happen.

So it may be a race in tmm that needs the load of the full test, or the VM
starving tmm for 10 s. Not seen on macOS, Linux, FreeBSD or NetBSD.

Next time: when it fails, record `ps -H -o pid,tid,stat,wchan` for tmm,
whether the second server's socket still exists, and the tmux processes
left. On OpenBSD a debugger can only attach to its own descendants unless
`kern.global_ptrace` is set, so start tmm under one, or use `ktrace`.
`ktrace` slowed tmm enough to hide the other race found then, so try the
process list first.

## Input typed before tmm starts is discarded

When tmm starts, vaxis puts the terminal in raw mode with `TCSAFLUSH`, which
discards input not yet read. A key pressed in the first moments of launch,
about 20 ms on macOS and 47 ms on the OpenBSD VM, is lost: a `q` then does
not quit tmm. This is vaxis behaving as designed, not a tmm bug. Keeping
the input would need vaxis to enter raw mode with `TCSANOW`.
