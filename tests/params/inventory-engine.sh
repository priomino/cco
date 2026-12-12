#!/bin/bash
# inventory-engine.sh - runs inside the engine image (docker run -i --network none ... bash -s).
export PATH="$HOME/.local/bin:$PATH" COLUMNS=250 NO_COLOR=1
BIN="$HOME/.unsloth/llama.cpp/build/bin"
export LD_LIBRARY_PATH="$BIN:$LD_LIBRARY_PATH"
mkdir -p /tmp/p
"$BIN/llama-server" --help > /tmp/p/llama-server.help 2>&1 < /dev/null
"$BIN/llama-server" --version > /tmp/p/llama-server.version 2>&1 < /dev/null
timeout 60 unsloth --version > /tmp/p/unsloth.version 2>&1 < /dev/null
timeout 60 unsloth run --help > /tmp/p/unsloth-run.help 2>&1 < /dev/null
timeout 60 unsloth studio --help > /tmp/p/unsloth-studio.help 2>&1 < /dev/null
for f in /tmp/p/*; do echo "@@@FILE $(basename "$f")@@@"; cat "$f"; echo; done
echo INVENTORY_ENGINE_DONE