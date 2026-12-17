#!/bin/sh
# Talk to `moonwake mcp` over stdio with plain JSON-RPC lines: initialize, list tools, read capabilities and query the
# live desktop map. No API key needed; moonwake_task is the only tool that may escalate to a model.
set -eu
BIN="${MOONWAKE:-moonwake}"
printf '%s\n' \
    '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"smoke","version":"1"}}}' \
    '{"jsonrpc":"2.0","method":"notifications/initialized"}' \
    '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}' \
    '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"moonwake_capabilities","arguments":{}}}' \
    '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"moonwake_desk","arguments":{"command":"plan goal=changed since=120"}}}' \
    | env -u OPENAI_API_KEY "$BIN" mcp
