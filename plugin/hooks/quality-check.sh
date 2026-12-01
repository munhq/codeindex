#!/bin/sh
# PostToolUse hook: after the agent edits a code file, tell it when the code it
# touched is a near clone of other code or a function over the complexity
# limits. The agent reads the finding at once, while the edit is still its
# current task, and fixes it in the same change.
#
# `codeindex check --hook` reads the hook JSON from stdin, checks the functions
# that hold the new text, and prints a `block` decision with the findings as
# the reason. With no finding it prints nothing.
#
# Set CODEINDEX_CHECK=0 to turn the hook off. Every failure path is silent: a
# missing binary or a failed index never blocks the agent.
set -u
[ "${CODEINDEX_CHECK:-1}" = "0" ] && exit 0

bin=""
if command -v codeindex >/dev/null 2>&1; then
    bin="$(command -v codeindex)"
else
    for c in "${XDG_CACHE_HOME:-$HOME/.cache}/codeindex/bin/"codeindex*; do
        [ -x "$c" ] && bin="$c" && break
    done
fi
[ -n "$bin" ] || exit 0

"$bin" check --hook 2>/dev/null
exit 0
