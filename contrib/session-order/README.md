# session-order/

Make tmux's next and previous session keys step through sessions in the order
tmm lists them, so a list you have arranged by dragging or `J`/`K` is the
order the keys follow too.

tmm publishes that order while it shows a server, in the server option
`@tmm_order`: session ids, space separated, first listed first. It sets it
when the order changes and unsets it when it quits or switches to another
server. That option is all tmm writes; it binds no keys.

`tmm-step.sh` is what a binding runs. It reads the option, finds the display's
session in it, and switches to the one after or before, wrapping at the ends.
Without the option, because no tmm is running, or for a session the order does
not name, it steps as tmux does, so the keys keep working either way.

## Install

In `~/.tmux.conf`, replacing tmux's own `(` and `)`:

    bind ) run-shell '/path/to/tmm/contrib/session-order/tmm-step.sh next "#{client_name}"'
    bind ( run-shell '/path/to/tmm/contrib/session-order/tmm-step.sh prev "#{client_name}"'

Then `tmux source-file ~/.tmux.conf`. Any other key works the same way.

Two tmm instances on one server both publish, and the last to change its order
wins.

## Not yet tested

`tests/session_order.py` covers publishing, the keys following the order both
ways, and the option going away when tmm quits. Two paths have no test:

- Unsetting the option when tmm switches to another server. It runs the same
  unset as quitting, which is tested, but nothing checks it on the switch.
- psmux. Whether it keeps server user options like `@tmm_order` is unchecked;
  if it does not, the set fails quietly and the keys step as they would
  without tmm.
