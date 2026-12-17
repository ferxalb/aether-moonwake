# Security policy

AETHER Moonwake controls a desktop on behalf of software agents, so its own defects can become your security problems. Please report vulnerabilities privately.

## Supported versions

| Version | Status |
| --- | --- |
| 0.4.x (Research Preview) | security fixes on the latest release |
| older or unreleased builds | not supported |

This is a research preview. It is not meant for unattended use on machines that hold sensitive data.

## Reporting a vulnerability

Use GitHub's private vulnerability reporting on this repository: **Security → Report a vulnerability**. Do not open a public issue. Include:

- the version (`moonwake version`), platform and session type (`moonwake capabilities`)
- steps to reproduce, and what you expected compared with what happened
- the impact, for example unconfirmed consequential action, input to the wrong window, data leaving the machine, a confirmation bypass, or memory corruption through the C ABI or MCP input

Remove personal data from the report, including screenshots, window titles, user names, host names and API keys.

We aim to acknowledge reports within 7 days and to agree on a disclosure date with you. We will credit you in the release notes unless you prefer otherwise.

## Scope

In scope:

- the `moonwake` binary, `libmoonwake.a` and `libmoonwake_core.a`, the C headers, the MCP server and the local service socket
- packaging and installation scripts in this repository
- bypasses of the safety controls: confirmation of consequential actions, takeover and cancellation, snapshot-bound references, secure-field handling, the launch allowlist, and verification (reporting `Done.` without an observed effect)

Out of scope:

- anything a trusted MCP client is allowed to do by design (it can observe and control the desktop)
- the X11 security model itself: any client on your X display can capture and inject input
- vulnerabilities in third-party applications that AETHER Moonwake automates

## Hardening notes for users

- Give MCP access only to clients you trust. Use `--confirm deny` when no person can approve consequential steps.
- The local service socket is created with mode 0600 in `$TMPDIR`. Keep `$TMPDIR` private to your user.
- Do not escalate tasks to a model while sensitive content is on screen. Screenshots are not redacted. See [PRIVACY.md](PRIVACY.md).
- Verify downloaded archives against `SHA256SUMS` before you install them.
