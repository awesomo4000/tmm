# tmm : tmux micro manager

<p align="center">
  <img src="img/tmm-micromanager.webp" width="800" alt="A cel-shaded pointy-haired boss micromanaging tmux windows beside a tmm sidebar for goose-protocol and haunted-toaster." />
</p>

A skinny libvaxis sidebar for ordinary tmux sessions. Run it beside your workspace terminal. One scrolling list contains servers, displays, and sessions with every pane and its current directory.

## Build and run

Requires Zig 0.17.0 and tmux. Zig fetches libvaxis, the one dependency, from its public repository, with the revision and content hash pinned in `build.zig.zon`; tmux itself is run as a program, `tmux` on `PATH`. Tested with tmux 3.8. No sibling checkout or JavaScript runtime is needed.

The whole test suite (`mise run test`) also passes on Linux Mint 22.3 with tmux 3.4, and the integration suite on Ubuntu 24.04 under WSL with tmux 3.4. Linux x86-64 and ARM64 builds do not require libc. On older tmux versions without centered messages, display identification appears in the status line for five seconds. See [portability-report.md](portability-report.md) for build results on other targets.

On Windows, tmm builds natively and runs against psmux 3.4, which it finds on `PATH` as `psmux` and recognises from `psmux -V`. psmux runs a server per session, so tmm polls every 500 ms there instead of following a control client, which hears only its own session, and reads each pane's directory and command every five seconds, since psmux asks Windows for them afresh on every listing. Run inside a psmux pane, tmm uses that pane's `-L` namespace. Agents are found by their hooks only: there is no `ps` to read the process table from, and psmux names a pane's shell, not what runs in it. A native Windows build of tmux can be used instead with `--tmux` (or `TMM_TMUX`): tmm treats it as tmux, since its `-V` does not name psmux, and follows it through a control client as on Unix. Against tmux 3.8, `--dump` and a control client were checked on Windows; the sidebar was not. The test suite needs Unix pseudoterminals and does not run on Windows, apart from the unit tests, which pass there; the psmux support was checked by hand on Windows.

```sh
zig build
./zig-out/bin/tmm
```

`zig-out/bin` holds only a build for the machine you are on. A build for another system goes to `zig-out/<os>-<arch>`, so it replaces neither that nor a build for a third:

```sh
zig build -Dtarget=x86_64-linux     # zig-out/linux-x86_64/tmm
zig build -Dtarget=aarch64-freebsd  # zig-out/freebsd-aarch64/tmm
zig build -Dtarget=x86_64-windows   # zig-out/windows-x86_64/tmm.exe
```

The default launch lists the default server and discovers other running sockets in `$TMUX_TMPDIR/tmux-UID`, or `/tmp/tmux-UID`. Discovery happens at startup. Custom socket paths can be added explicitly:

```sh
./zig-out/bin/tmm -L work --server experiments
./zig-out/bin/tmm -S /tmp/work.sock --server-path /tmp/other.sock
```

`-L` or `-S` selects the initial server and disables automatic discovery, useful for isolated setups. Repeat `--server` or `--server-path` to add entries. Clicking a server clears the previous display target before loading its displays and sessions.

`--tmux PATH` runs that tmux binary instead of the one on `PATH`, for every server; `TMM_TMUX` sets the same thing for a shell profile, and the flag wins over it. tmm tells psmux from tmux by the binary's `-V`, whatever it is called. A path that does not exist is reported by name, by `--dump` and in the sidebar.

## Navigation

The name at the top is drawn in block letters in the aurora field, with `tmux` over `µmanager` to its right when there is room, the `t` above the `µ`, centred on the banner's height and a row low when that cannot be exact. Each launch picks the letters at random from `quadrant`, `slant`, `chunky`, `block`, `heavy`, `round`, `light`, `double`, `pipes` and `ascii`; `TMM_BANNER=<name>` asks for one. `plain`, the one-line title, is what a window too narrow for the banner gets, and is never picked at random.

A bar in the left gutter marks a session, the way a card's edge does, from its first pane through the blank row after its last, unbroken, leaving the session's name clear (a folded session, with no panes showing, has the bar beside its name instead), with a half circle growing out of it at a pane's own row. The half circle is the Powerline rounded cap (U+E0B4), which Ghostty and other terminals that draw Powerline shapes themselves show in any font; elsewhere it needs a Nerd Font or similar, and shows as a missing-glyph box without one. The selected session keeps a bright green-cyan bar, its half circle marking the current pane, and sits on a dark blue-teal card the height of its bar, from its name through the blank row after it, fading toward the terminal's background along a cubic curve that holds the colour through most of the row and drops late, to within a step or two of the background at the right edge. tmm asks the terminal for that background at start, and assumes a near black until it answers. The pointer's session gets the same bar, much dimmer, and no card. The keyboard cursor uses the same bar. Click selects. The bar goes when the sidebar loses focus. A pane is not told when the pointer merely leaves it, so moving off without clicking elsewhere leaves the bar on the last row. Wheel scrolling moves the list without activating anything. When the display moves to another session, from tmm or from tmux, the list scrolls to keep that session in view with the ones either side of it, so the next one is already showing; when not all of it fits, the next session wins over the previous one. A resize does the same. The list stays where the wheel left it until the display moves again or the window is resized. `j`/`k` or arrows step between sessions, skipping panes, servers and displays; Enter switches the selected display to the session, leaving whichever pane is current there. Panes, servers and displays are picked with the mouse. Drag a session by its name or any of its panes to put it somewhere else in the list (a press that does not move is still a click), or press `J`/`K` (Shift-arrows too) to move the session under the cursor down or up; Escape during a drag puts it back. `1` to `9` and `0` switch the selected display to the first ten sessions as listed, so the numbers follow whatever order you have arranged; each of those sessions shows its number, quietly, just after its fold arrow. `n`, like `[new]`, opens the field for a new session's name. `?` opens a panel of the key bindings over the bottom of the list; `?`, Escape or `q` closes it; `q` only quits when the panel is closed. The order lasts as long as tmm runs, and a new session goes to the bottom. tmm also keeps it in the server option `@tmm_order`, session ids first listed first, and unsets it when it quits or shows another server, so tmux's own next and previous session keys can step through the list as arranged: `contrib/session-order/` has the script to bind them to, and falls back to tmux's order when no tmm is running. `[sort]` beside `[new]`, or `s`, puts the sessions back in the server's order, which is the order tmux's own next and previous session keys (`(` and `)` after the prefix) step through: by name, byte for byte, so capitals come before lowercase and `10` before `9`. The mark after `[sort]` says what keeps the order, and clicking it, or `a`, steps to the next: `Ⓜ`, manual, so the list stays as arranged, or `Ⓐ`, automatic, following the server, so a new session goes in by name where tmux will step to it rather than at the bottom. Moving a session by drag or `J`/`K` is choosing an order, so it goes back to `Ⓜ`; Escape during a drag puts the `Ⓐ` back with the session. `q` or Ctrl-C exits.

Click the `▼` before a session name, or press space on it, to fold the session to that one row; `▶` opens it again. A folded session's name turns green when an agent in it shows a check, so a finished turn is not hidden by the fold. Folds last until tmm exits.

1. Pick a server.
2. Pick the display you want to control. Each display row shows `terminal app : session name`, for example `Ghostty : tmm coding`. Parent-process tracing finds the terminal app; matching names get a tty suffix for disambiguation, and unknown owners fall back to the tty. SSH connections are labeled SSH because the remote terminal app is not visible.
3. Click a pane to show its exact session, window, and pane. To switch a session without choosing a pane, highlight its name and press Enter.

Click a session name to rename it inline. The first text you type replaces the existing name. Enter saves, Escape cancels, and arrows, Backspace, and Ctrl-U edit the field. Renaming uses the stable session ID and does not switch displays. A duplicate or invalid name leaves the editor open for correction.

`--client` can preselect an attached tty at startup. `--label main-workspace` gives the selected display an invocation-local friendly label. Internal IDs and PIDs are not shown in the sidebar.

Click the `✶` at the end of the selected display, or press `b`, to identify it. Hovering a display and pressing `b` identifies that row instead. The chosen terminal shows a text marker steadily for five seconds; other terminals are unaffected. Terminal output continues updating and key presses do not dismiss the label early.

The current pane is read from `list-clients`, which expands its formats per client. `display-message -c <client>` looks like the way to ask where one client is, but `-c` only selects the client for client-specific formats: the target the formats expand against is the server's current pane, so it answers the same for every client and does not move when a client navigates.

Accents take their colour from a four-corner field (`src/aurora.zig`; every colour tmm draws in is named in `src/palette.zig`, first by what it looks like and then by its job): pink to violet along the top, purple to teal along the bottom, stretched over the list as drawn rather than the whole window. The title and headings take it as is, session names faded, and whatever is current lifted toward white. Pane directories take the faded field too. Server and display names are green, so they stand apart from the pink headings. They are indented like panes, and the selected server and display carry a bright `➤` on the left in place of a bar; the one under the pointer shows it dimmed. Status colours are left alone, so a symbol's colour still means its state. A `▸` at the left edge marks the selected display’s current pane; hover does not move that marker. Click `[new]` beside the sessions heading to enter a name, then Enter to create or Escape to cancel. Creation uses the selected display’s current pane directory, names the session and first window, and switches that display into the new session. Other displays stay where they are. Select a display before creating a session. When only one display is attached and none has been chosen, at launch or when the first one attaches, it is selected for you; a chosen display that detaches stays chosen, so the next command reports it gone instead of acting on another. Click a pane to focus it on the selected display. The current pane marker follows native tmux navigation too. A session's directory follows its name, dimmed, with the home directory abbreviated to `~`: the directory most of its panes are in, since the panes of a session usually share one. A pane shows its own directory only when it is somewhere else. Both follow changes to the panes' working directories. Session names are drawn from the blue and teal end of the field so they stand apart from the directories. Process names have a flat colour each, never the gradient: Claude a muted orange, Codex a sky blue, other agents their own, and everything else a soft slate. A pane's status symbol carries the state colour; an idle agent's name stays in plain text so a row of idle agents is still readable.

## Agents

Every pane appears under its session. Ordinary panes show their current command; agent panes show their agent name and status indicator. Codex, Claude and Antigravity status is inferred from known controls near the live bottom of the pane screen and from recognized terminal-title signals. Claude activity lines are recognized even when they omit the interrupt hint. Antigravity's is read from the status line it keeps at the bottom of its screen: `esc to cancel` while a turn runs, `? for shortcuts` while it waits, and blocked when a `↑/↓ Navigate` menu sits above it, as an approval or the folder trust question does. The detector adapts selected rules from [Herdr](https://github.com/herdrdev/herdr/tree/b9ce96869e89937278d673d70ae4c135dd318469/src/detect/manifests); provenance and its Apache license are recorded in `THIRD_PARTY_NOTICES.md`.

| Symbol | Meaning |
| --- | --- |
| `●` | Working |
| `!` | Waiting for approval/input |
| `✓` | Completion awaiting acknowledgement |
| `○` | Idle, no outstanding completion |
| `?` | Present, status unknown |

A known working-to-idle transition produces a completion once idle has lasted a second, however often tmm looked in that time, so a pause between tool calls is not taken for a finished turn. A first observation of an already-idle process does not prove a completed turn. Explicit `@agent_state=done:<receipt>` can establish a completion immediately. A checkmark remains until clicking that agent successfully navigates to its pane. Acknowledgement applies to the exact receipt and process identity shown when clicked, so an older click cannot clear a newer completion. Outstanding completions remain visible when the pane starts another turn.

The controller also reads explicit `@agent_hint`, `@agent_state`, `@agent_session_id`, and `@agent_status_text`. Nonempty explicit state overrides screen classification. Without a hint it recognizes executable names for Codex, Claude, Aider, OpenCode, Gemini, and Antigravity (its `agy` command runs a program named `antigravity`) through pane process ancestry. Automatic screen classification currently supports Codex, Claude, and Antigravity; other agents can report explicit states.

Agent screens are re-captured when the pane produces output. `%output` on the control stream is exact and per pane, but tmux only sends it for the session that stream is attached to, so `window_activity` covers every other session. It is reported for every window whatever any client is looking at, and rides along with the pane listing at no extra query.

Screen detection is heuristic, not an agent protocol. Quiet output alone is never a completion. Unsupported, changed, or unreadable screens remain unknown. Transitions entirely between polls can be missed. Explicit metadata can outlive its writer. Receipt tracking is local to the current controller worker and resets on restart or server switch; it is not yet durable. Automatic acknowledgement from GUI focus is not implemented. `--dump` includes `status_source` and `status_rule` for inspection, but its one-shot collection does not include the running controller's unread history.

Pane navigation validates the pane's membership in the requested session and window before switching. tmux active windows and panes have ordinary shared semantics: other clients viewing the same session/window can observe those selections. Only the chosen client's attached session is switched.

### Reported status

A program can say what it is doing instead of having its screen read: OSC 7501, the [Program Status Protocol](https://www.superlogical.com/rex/docs/build/program-status). tmm reads tmux over control mode and never sees a pane's own bytes, so the record reaches it out of band, as the `@tmm_status` pane option, which tmm reads for every pane on the server in the `list-panes -a` query it already makes. The pane option is needed rather than merely convenient: a control client is told about output only in the one session it is attached to, and an OSC 7501 written to a pane is consumed by tmux, which does not implement it, so it never reaches the text `capture-pane` renders either. The payload is the one the escape sequence carries, parsed by `src/reported.zig`.

The row shows the reported indicator instead of the inferred one, with the percentage for a `working` report that carries progress and the reason for a `blocked` one: `● sh 40%`, `! sh (permission)`, `✗ sh`. `error` has no screen-detectable equivalent at all. The unread `✓` is not added to a reported state, because that mark exists for an inferred completion that may be stale and a report is current by construction.

A record ends when the specification says it does. `working` and `blocked` end when the program that wrote them exits or the next shell prompt starts, `idle` with them, and `done` and `error` outlive both, since those are the two a person has not looked at yet. tmm has no OSC 133 prompt marks, because it never sees a pane's bytes, so it reads the same moment off the process table: a pane whose own shell runs nothing is at its prompt. That is structural rather than by the foreground's name, because a reporter running as `sh build.sh` has a shell's name and is alive, as a child of the pane's shell. A pane whose own process is the program (`tmux new-window claude`) is never at a prompt, so its record lasts as long as the pane. Without this an agent killed by `kill -9`, which sends no clear, read as working forever; `tests/reported_lifetime.py` kills one that way.

The parser follows revision 0.4 where it is specific: a report that breaks a limit, has an `id` outside the grammar, or carries a `title` or `msg` that is not base64 of control-free UTF-8 is discarded whole rather than drawn without the bad part; a malformed pair is skipped and the rest applies; `kind` means something only with `blocked` and `progress` only with `working` or `blocked`. A title longer than the row is cut on a character boundary.

`contrib/agent-status/` emits it: a generic reporter, one hook mapping for Claude Code and Codex, and an extension for omp, opt-in and installed by nothing. The reporter also writes the escape sequence to the pane's tty, which is the protocol itself and costs nothing; a terminal that reads OSC 7501 sees it when the agent runs outside tmux. `tests/agent_hooks_sidebar.py` runs the real hook, detached as Claude Code runs it, across two sessions, and `tests/claude_hook.py` checks the record each event leaves, with payloads shaped as Claude Code sends them.

None of this replaces the screen detector, and it is not meant to. The detector needs no cooperation from anything -- no hooks, no config, no agent support -- which is why it stays the default and keeps deciding every pane that reports nothing. What it cannot be is certain, and that is the whole difference: a report is believed where one exists, and where none does nothing changes.

## Inspection and tests

```sh
./zig-out/bin/tmm --help
./zig-out/bin/tmm -L work --dump
zig build test
python3 tests/integration.py
mise run test          # the suite
mise run clean-tests   # remove what a killed test run left in /tmp
```

The suite cleans up before it starts. The suites create sockets and directories under `/tmp` with `tempfile.TemporaryDirectory`, which cleans up when a test exits normally and not when one is killed by a timeout, so iterating on a failing test accumulates tmux servers; 47 directories had built up across sessions before this was noticed, and an orphaned server from a previous day once made a clean build look like a regression.

Because the agent state machine is pure, its tests are observation sequences, and some are generated: random sessions checked against invariants on every step (transitions chain, completions only follow work, an old acknowledgement never clears a newer completion, a report outranks the screen, the same seed takes the same steps), and sessions laid out in time and sampled every 16 ms to every 2 s, which must complete the same turns, also when the clock handed to the machine is set back at random moments by up to a day. The machine counts only the time between one observation and the next, and time running backwards as none passing, so a clock set back costs at most one observation's wait and never completes a turn. The seed is the test runner's, so `zig build test --seed=0x2a` repeats a run exactly, and a failure prints the seed to repeat it with.

`--dump` emits a read-only JSON snapshot without opening the UI. `mise run test` builds, runs the unit tests, then runs the end-to-end tests side by side through `tests/run.py`, in about 15 seconds. They wait on conditions rather than fixed sleeps, so a slow machine takes longer instead of failing. Tests use unique sockets and disposable files under `/tmp`, never the default server. Every harness finds what it runs rather than naming it: the binary from the file's own location, `tmux` from `PATH`, so a checkout runs wherever it is cloned and against whichever tmux is installed. `tests/screen.py` is shared rather than copied, because a constant copied into a dozen files is a constant that only gets changed in one of them. They cover shell and agent pane navigation, client isolation, sidebar mouse input, blink, unusual names and paths, resizing, disconnection, switching servers, failures, and exit.

`tests/reconcile_stress.py` churns panes with no settle between operations, which is what it takes to hit the window the gentle oracle almost always misses: the one divergence that prompted it took six suite runs to appear and never reproduced in forty isolated ones, while the stress version diverged in two of three runs against the code without the guard and none of five with it. The race was in the check rather than the model. The collector drains events, applies them, runs a full query, then compares; a pane created during that query is in the query and not in the model, and the model is not dirty, because the event saying so is still in the queue. `State.isDirty` answers whether the model knows it is stale, which it cannot when the news has not been delivered, so the collector now also notes a counter of queued notifications before the query and skips the comparison if anything arrived while it ran.

## Implementation and remaining work

`src/sidebar.zig` builds sidebar rows and discovers conventional server sockets. `src/main.zig` owns rendering and interaction. `src/backend.zig` reads tmux on a worker -- a control-mode client for events, so tmm learns of a change as it happens rather than by polling processes -- and handles navigation requests. `src/cmstream.zig` and `src/control.zig` are that control-mode transport and its parser, and `src/quiet.zig` picks the session it attaches to, so a plain `tmux attach` still lands on the session last used; `src/state.zig` and `src/reconcile.zig` keep the incremental model and check it against full queries. `src/model.zig` handles length-prefixed and separated records and client identity. Agent state is its own module, with no tmux in it: `src/agentstate.zig` is a state machine fed plain observations of a terminal (its agent, a state word, its screen when read, its own status report, whether it printed, the time), which says what state the terminal is in, what changed, and when its screen is worth reading again. It does no I/O and reads no clock, so the same observations always give the same steps. `src/status.zig` is its screen classifier and `src/reported.zig` its parser for reported status; `src/backend.zig` gathers the observations from tmux.

All requests stay within the selected server. Display identity includes tty/name, PID, and creation timestamp. Disconnects require explicit selection again. Failed refreshes retain the previous snapshot and display the tmux diagnostic.

Reads span several commands, and client revalidation is separate from mutations, so topology can change between them. A tmux command has no deadline: one that hangs holds up the collector until it returns. Persistent display registration, focus hooks, durable completion storage, broader agent support, and event-driven refreshes remain follow-up work. No hooks or layout changes are installed. The one thing tmm writes to a server unasked is the `@tmm_order` option, below.

## The compositor, and where it went

tmm used to have two more modes. `--shell` drew a libghostty-vt terminal beside the sidebar, and `--panes` composited a tmux session's panes itself -- one libghostty-vt terminal per pane, fed from `%output` before tmux's own parser runs -- which is what let kitty graphics through a stock tmux. It worked, and it became a reimplementation of the tmux client one piece at a time: the prefix, repeat bindings, focus, session switching, sizing. So tmm went back to being a controller, and the terminal work moved outward, to a compositor that owns its own pseudoterminals and runs tmux in one of its windows.

The last commit with both modes is tagged `compositor-final`. It is kept as a stable reference rather than history to dig through, because the libghostty-vt integration, the PNG decoding, the kitty placement and their tests are being adapted elsewhere: `git show compositor-final:src/surface.zig`, and its README and `handoff.md` record what was measured and why.

## TODO

- [ ] Find the exit-time leak report that will not reproduce. It was seen twice on a real server, around 27 `DebugAllocator` reports on quit, and twenty scenarios built to provoke it all exited clean -- including the server dying first, which was the suspected trigger. The reported line numbers interleave frames that cannot belong to one call, so they are not the real sites. What was tried and ruled out is in `git show compositor-final:handoff.md`, section 9.
- [ ] Report status from pi, as Claude Code, Codex and omp now do. Like omp, it has no command hooks, only extensions loaded into its own process, so `contrib/agent-status/omp-status.ts` is the starting point; check its events against pi's own before reusing the mapping. See that directory's README.
- [ ] Keep the arranged session order across restarts, perhaps per display, since different displays tend to be working on different sets of sessions.
- [ ] Fade the selected session's card into the terminal's real background when the terminal can say what it is. Some terminals do not answer the background colour query, so the card fades into an assumed near black.
- [ ] A setting for terminals that cannot draw the half circle on the session bar, falling back to a plain glyph.

## License

This project is licensed under the [Mozilla Public License 2.0](LICENSE). Third-party attribution and license information are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
