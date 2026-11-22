# agent-status/

Make an agent report what it is doing, so the tmm sidebar can show a state the
agent knows rather than one worked out from its screen.

This does not replace the screen detector, and is not meant to. That detector
works with no cooperation from anything -- no hooks, no config, no agent
support, nothing installed -- which is why it stays the default and keeps
running for every pane. What it cannot do is be certain: quiet output is never
a completion, a transition between two polls is missed, an unrecognised screen
stays unknown, and `error` has no screen it can be recognised from at all. A
report has none of those failure modes, so where one exists it is believed
first. Where none exists, nothing changes.

tmm already reads the record and draws it (`src/reported.zig`,
`src/sidebar.zig`). What was missing was anything that emits it. These are the
pieces: a transport, one mapping from Claude Code and Codex hook events onto
it, and an omp extension that does the same from omp's events.

Nothing here is installed by default, and nothing touches your agent config
unless you run the installer or edit the file yourself.

## The files

- **`tmm-report.sh`** — the emitter. Takes `key=value` options and writes one
  OSC 7501 record to the tty of the tmux pane it is running in. Useful on its
  own, from anything that knows what it is doing: a build script, a deploy, a
  long migration.

      tmm-report.sh state=working app=terraform progress=40
      tmm-report.sh state=blocked kind=permission
      tmm-report.sh state=done app=terraform
      tmm-report.sh state=clear

  It does nothing at all outside tmux, so it is safe in a script that runs in
  both places.

- **`agent-status-hook.py`** — the mapping. Reads a Claude Code or Codex hook
  event from stdin and calls the emitter. One script for every event and both
  agents; the event name is in the JSON, and the argument says which agent,
  `claude` when there is none.

- **`settings-snippet.json`** — the `hooks` block to merge into your Claude
  Code settings.

- **`codex-hooks-snippet.json`** — the same for Codex's `~/.codex/hooks.json`.

- **`omp-status.ts`** — the mapping for omp, as an extension, since omp has
  no command hooks. It runs inside omp and calls the emitter beside it.

- **`install.sh`** — copies both scripts to `~/.claude/hooks/tmm/`, or with
  `codex` to `~/.codex/hooks/tmm/`, and prints the snippet. It does not edit
  your config; merging is left to you, because a config file has other hooks
  in it and clobbering those would be worse than a manual step. With `omp` it
  copies the extension and the emitter to `~/.omp/agent/extensions/tmm/`,
  which is the whole install: omp loads every extension directory it finds.

## What this needs to be running

The agent has to be in a tmux pane on the server tmm is watching. That is the
only requirement, and it is the normal way to use tmm, which is a view over
tmux rather than over one shell.

tmm reads the record from the `@tmm_status` pane option, which it reads for
every pane on the server in the `list-panes -a` query it already makes, so a
report from any session reaches it. That route is necessary rather than
belt and braces: tmm talks to tmux over control mode and never sees a pane's
own output, and even a client that decoded the control stream would be told
about output in the one session it is attached to and no other -- measured,
not assumed: a control client attached to session A hears nothing about
output in session B.

The emitter also writes the OSC 7501 itself to the pane tty. That is the
protocol, it costs one write, and a terminal that reads OSC 7501 picks it up
when the agent runs outside tmux. Inside tmux it goes nowhere, because tmux
consumes an OSC it does not implement.

A record lasts as long as the program that wrote it, as the protocol says.
Once the pane is back at its own shell's prompt, tmm stops showing a
`working`, `blocked` or `idle` record, so an agent that crashes without
sending its clear does not read as working forever; `done` and `error` stay.
One consequence when trying the reporter by hand: `tmm-report.sh
state=working` typed at a prompt shows nothing, because by the time tmm
looks the pane is at its prompt again. Run something alongside it, or report
`done`.

Nothing here is a failure mode when tmm is not up. The emitter exits 0 and
silently with no tmux, with a stale pane id, and with nothing reading the pane.
Forty reports into a pane running a full-screen TUI leave its display byte for
byte unchanged, so leaving the hooks installed costs nothing.

### Why the record is not scraped instead

A reasonable idea, since tmm already captures pane text for the detector: have
the capture look for OSC 7501 too. It cannot work. tmux parses the pane's
output into a grid and an OSC it does not implement is consumed there, so the
sequence never reaches the screen `capture-pane` renders -- with `-e` or
without it, measured both ways. The pane option is what gives the capture path
a reliable signal instead, and it rides the same query.

## Install

    contrib/agent-status/install.sh            # Claude Code
    contrib/agent-status/install.sh codex      # Codex
    contrib/agent-status/install.sh omp        # omp

For Claude Code, merge `settings-snippet.json` into `~/.claude/settings.json`
under `hooks`. For Codex, merge what the installer prints into
`~/.codex/hooks.json`: it is `codex-hooks-snippet.json` with your home
directory written out, the way Codex's own hooks name their scripts. Either
way, if an event already has hooks, add this one to its `hooks` array rather
than replacing it. Codex then holds the new hooks back until they have been
reviewed, which is done under `/hooks` in codex. omp needs nothing merged;
it loads the extension the next time it starts.

## What maps to what

| Event | Reported |
| --- | --- |
| `UserPromptSubmit` | `working` |
| `PreToolUse` | `working`, with the tool name; at most once a second while already working |
| `PermissionRequest` | `blocked`, `kind=permission`, with the tool name |
| `PostToolUse`, `PostToolUseFailure`, `PermissionDenied`, `ElicitationResult` | `working`, only from `blocked`: the prompt was answered |
| `Notification` `permission_prompt` | `blocked`, `kind=permission` |
| `Notification` `elicitation_dialog`, `elicitation_url_dialog`, `agent_needs_input` | `blocked`, `kind=question` |
| `Notification` `idle_prompt` | `idle`, only from `working` |
| `Stop` | `done` |
| `StopFailure` | `error` |
| `Interrupt` (Codex) | `idle` |
| `SessionEnd` | `clear` |

A Notification is mapped by its `notification_type`. Its `message` is the
sentence a person reads, so an earlier version that keyed on `message` never
matched a real payload; only a release old enough to send no type is read from
its text, for the two messages it is known to send.

The tool events after a prompt are what take a pane off `blocked` once you
answer. They fire on every tool call, so the hook remembers the state it last
reported, per session in `TMPDIR`, and in the ordinary case reads that one
small file and does nothing else. Before them only the next `PreToolUse` could
end a block, and the rate limit could drop it, so approving quickly left `!`
showing.

`Stop` is `done` because the protocol's `done` means finished with a result
you have not looked at, which is what the end of a turn is. Reporting `idle`
hid the completion that tmm's screen detector would otherwise have marked,
since a report always outranks it.

The mapping follows tuios's Claude Code integration, which cites Claude Code's
hook documentation for each event; `notes/tuios.md` in the repository compares
the two.

Anything else is ignored on purpose. A report replaces a record completely, so
mapping an event whose meaning is unclear would overwrite a known state with a
guess.

Subagent events never report. They carry `agent_id`, and `SubagentStop` is
skipped even without one, because it can arrive after the main turn has
already stopped and would otherwise mark an idle pane as working. That rule is
taken from the Herdr integration rather than reasoned out here.

## Why it writes to the pane tty

This is the part worth reading before changing any of it, because the two
obvious routes are both closed and were measured closed, not assumed:

1. **The hook cannot write to the terminal.** Claude Code command hooks run in
   their own session with no controlling terminal: opening `/dev/tty` fails,
   inside tmux and out. Their stdout goes to the agent — recorded in the debug
   log, or fed back as context on a few events — and never to the screen.
2. **`terminalSequence` does not carry it.** The documented way for a hook to
   emit an escape sequence is a `terminalSequence` field in its JSON reply,
   but it passes a short allowlist: window and icon titles, desktop
   notifications, a bell. An OSC 7501 put through it does not arrive.

What a hook *does* inherit is the environment of the pane it ran in, including
`$TMUX` and `$TMUX_PANE`. So the emitter asks tmux for `#{pane_tty}` and
writes there. A write to a pane's tty from a process with no controlling
terminal arrives as that pane's output, which is the same path a `printf` from
a shell in the pane takes. Inside tmux that goes nowhere, as above, so the
emitter also sets the `@tmm_status` pane option, which is what tmm reads.

`$TMUX` also carries the socket, which matters — tmm is often watching a
server that is not the default one, and a bare `tmux` would address the wrong
one.

`tests/agent_hooks_sidebar.py` runs these scripts with the hooks detached into their
own session, so a change that reintroduces a dependency on `/dev/tty` fails
the suite rather than passing it.

## Why there is no percentage

`progress=N` is in the protocol and the sidebar draws it, but the Claude Code
hook never sends one: nothing in a hook event says how many tool calls a turn
will take, so any percentage would be invented. What the hook does know is
which tool is running, which it sends as the title, and the sidebar shows that
during long work instead. A program that genuinely knows its own fraction —
a build, a deploy, a migration — should pass `progress=` to `tmm-report.sh`
directly.

## Codex

Codex's hooks are close enough to Claude Code's to share the mapping, which
was measured rather than read: Codex 0.166 ran a hook on every event from a
pane on a disposable tmux server, writing down what it was given.

- Its hooks also run with no controlling terminal, and also inherit `$TMUX`
  and `$TMUX_PANE`, so the emitter finds the pane the same way.
- The payload has the same fields under the same names: `hook_event_name`,
  `session_id`, `tool_name`, plus a `turn_id`.
- An approval runs as Claude Code's does, `PreToolUse`, then
  `PermissionRequest` while the prompt is on screen, then `PostToolUse` once
  it is answered. Before that, Codex tries the command in its sandbox, and the
  refusal arrives as a `PostToolUse` too; it changes nothing, because only a
  blocked pane is moved by one.
- Escape mid-turn sends `Interrupt` and no `Stop`, so that event is mapped:
  `idle`, since the person stopped the turn and there is nothing unseen.
- It has no `Notification`, `StopFailure` or permission-denied event, so
  those rows never fire for it. A refused approval should therefore leave `!`
  showing until the next tool call or the turn's `Stop`; that case was not
  measured.

`tests/codex_hook.py` replays those payloads, in the order Codex sent them.

## omp

omp has no hooks that run a command. Its hooks are extensions, TypeScript
modules it loads into its own process, which subscribe to its events. So the
omp mapping is an extension, `omp-status.ts`, and runs `tmm-report.sh` for
each change. Running inside omp, it has the pane environment for free, and
no terminal question arises: the emitter runs as a child of omp.

The events were measured, not read: omp 18.16 ran in a pane on a disposable
tmux server with an extension logging every event it was given, through an
approval granted and one denied, the `ask` tool, Escape, and `/exit`.

| Event | Reported |
| --- | --- |
| `agent_start` | `working` |
| `tool_execution_start` | `working`, with the tool name; at most once a second while already working |
| `tool_approval_requested` | `blocked`, `kind=permission`, with the tool name |
| `tool_execution_start` for `ask` | `blocked`, `kind=question` |
| `tool_approval_resolved`, `tool_execution_end` for `ask` | `working`, once no prompt is left |
| `agent_end` | `done` |
| `agent_end`, last message stopped `aborted` | `idle` |
| `agent_end`, last message stopped `error` | `error`, with the message |
| `auto_retry_start` | `working` |
| `auto_retry_end` with `success: false` | `error` |
| `session_switch` | `clear` |
| `session_shutdown` | `clear` |

- Only a session with a UI reports. A subagent is a session of its own with
  no UI, in the same process, and its turn ending would otherwise mark the
  pane done while the main one works.
- A denied approval resolves like an approved one, `approved: false`, and the
  turn goes on: the model is told and answers. Both go back to `working`.
- Escape sends nothing of its own. The turn ends with `agent_end`, and the
  last assistant message's `stopReason` of `aborted` is what tells it apart.
- omp decides to retry an error in its own `agent_end` handler, after the
  extension has seen it, so `error` comes first and `auto_retry_start` puts it
  back to `working`.
- Prompts are counted. Parallel tool calls can each ask, and answering one is
  not working while another is still up.
- The clear at `session_shutdown` is waited for. omp exits once the handlers
  return, and a report still running then would leave the record behind.

The retry rows are from omp's source rather than a measured run, since an
error cannot be produced on demand. `tests/omp_hook.py` loads the extension
under bun, the runtime omp is built on, and replays the measured sequences
through a stand-in for omp's extension API.

## Antigravity

Antigravity (`agy`) has command hooks, and they were measured the same way:
agy 1.5.14 in a pane on a disposable tmux server, with a hook logging every
event through a turn, an approval granted and one refused, Escape mid-turn,
and `/exit`. There is no mapping for it here, because the events leave out
exactly the moments a sidebar needs:

- `PreToolUse` fires before an approval prompt, and nothing fires while it
  waits, so `blocked` cannot be reported.
- A refused approval and an Escape end the turn with no `PostToolUse` and no
  `Stop`, and `/exit` sends nothing, so the last report would be `working`
  long after the turn ended.
- A `PreToolUse` hook that replies `{}` denies the tool call. A status hook
  has to print nothing at all.

The good parts, should that change: hooks inherit `$TMUX` and `$TMUX_PANE`,
and the payload carries `hookEventName`. Meanwhile tmm reads Antigravity's
screen instead, which shows all of those states (`src/status.zig`).

## The other agents

Claude Code, Codex and omp are wired up, because they are the ones that could
be tested end to end here, and Antigravity is read from its screen, as above.
The shape transfers: `tmm-report.sh` has nothing agent
specific in it, so another agent needs only its own mapping from its own
lifecycle events, and whatever it offers in place of hooks. The two things to
check first for any of them are the two above — whether its hook has a
terminal, and whether it passes the pane environment through.
