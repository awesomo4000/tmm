#!/bin/sh
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.
#
# Switch a display to the next or previous session in the order tmm lists
# them, for tmux key bindings:
#
#   bind ) run-shell '/path/to/tmm-step.sh next "#{client_name}"'
#   bind ( run-shell '/path/to/tmm-step.sh prev "#{client_name}"'
#
# tmm keeps that order in the server option `@tmm_order`, session ids first
# listed first, while it shows the server. With no tmm running the option is
# unset, and this steps as tmux does, by `switch-client -n` or `-p`, so the
# keys keep working either way. A session the order does not name, or one that
# went before tmm noticed, gets the same fallback.
#
# run-shell gives this the server's `$TMUX`, so a bare `tmux` addresses the
# server the key was pressed on.

set -u
set -f # ids start with `$`, but no glob is wanted from them either

case "${1:-}" in
    next) step=-n ;;
    prev) step=-p ;;
    *) echo "usage: $0 next|prev CLIENT" >&2; exit 2 ;;
esac
direction=$1
client=${2:?usage: $0 next|prev CLIENT}
tmux_bin=${TMM_STEP_TMUX:-tmux}

fallback() {
    exec "$tmux_bin" switch-client -c "$client" "$step"
}

# The client's own session, from list-clients: display-message -c expands
# against the server's current pane, not the client's.
current=$("$tmux_bin" list-clients -F '#{client_name} #{session_id}' 2>/dev/null |
    while read -r name id; do
        if [ "$name" = "$client" ]; then printf '%s\n' "$id"; break; fi
    done)
[ -n "$current" ] || fallback

order=$("$tmux_bin" show-options -sqv @tmm_order 2>/dev/null)
[ -n "$order" ] || fallback

# shellcheck disable=SC2086 # split into words on purpose
set -- $order
count=$#
index=0
i=0
for id in "$@"; do
    i=$((i + 1))
    if [ "$id" = "$current" ]; then index=$i; fi
done
[ "$index" -gt 0 ] || fallback

if [ "$direction" = next ]; then
    want=$((index % count + 1))
else
    want=$(((index + count - 2) % count + 1))
fi
target=
i=0
for id in "$@"; do
    i=$((i + 1))
    if [ "$i" -eq "$want" ]; then target=$id; fi
done

"$tmux_bin" switch-client -c "$client" -t "$target" 2>/dev/null || fallback
