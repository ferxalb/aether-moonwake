# OpenDive

OpenDive is a desktop automation engine written in Zig. Run a local command on macOS, connect an MCP client over standard input and output, or embed the event loop in a host application through the C API.

## Try it on macOS

Install Zig 0.17.1 and the Xcode Command Line Tools. From the repository root, build the CLI and inspect its commands without granting desktop access.

```sh
cd libdive
zig build -Doptimize=ReleaseSafe
./zig-out/bin/opendive --help
```

Use `opendive do` for local commands that need no model. Desktop actions may require Accessibility and Screen Recording permissions. Only give trusted clients access to the MCP server. They can observe and control the desktop.

Model-assisted tasks can send instructions and screen content to OpenAI. Close sensitive windows first. Use `opendive key set` to read a key from standard input into the macOS Keychain. Set `OPENDIVE_MODEL` to a compatible model available to your account. Use `--confirm deny` to reject actions flagged for confirmation.

## Design

- **Human control.** By default, user input interrupts automation. A cancellation changes the generation so the host can discard pending actions.
- **Selective observation.** The core tracks damaged regions and accessibility updates. Hosts can request observations within a byte budget.
- **Deterministic integration.** A single writer feeds events and time into caller-owned memory. The core returns commands and deadlines. Platform calls and network I/O live in the runtime.

For embedding, start with [the C example](libdive/tests/c_abi_test.c) and [public header](libdive/include/dive.h). Allocate the size returned by `dive_memory_size`, initialize with `dive_create`, then alternate `dive_feed` and `dive_poll`. Refresh the deadline after each input and check the generation immediately before posting an action.

## Tests

Run these from `libdive`. The core suite includes a C consumer compiled against the public header.

```sh
zig build test
zig build test-runtime  # macOS only
```

[Apache License 2.0](LICENSE)
