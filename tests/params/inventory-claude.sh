#!/bin/bash
# inventory-claude.sh - runs inside the Claude Code image (docker run -i --network none ... bash -s).
export PATH="$HOME/.local/bin:$PATH" COLUMNS=250 NO_COLOR=1
mkdir -p /tmp/p
claude --version > /tmp/p/claude.version 2>&1 < /dev/null
timeout 60 claude --help > /tmp/p/claude.help 2>&1 < /dev/null
for f in /tmp/p/*; do echo "@@@FILE $(basename "$f")@@@"; cat "$f"; echo; done
echo INVENTORY_CLAUDE_DONE