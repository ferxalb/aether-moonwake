#!/bin/sh
# CLI quickstart against your current X11/XWayland desktop. No API key and no model: every step is local.
# Opens galculator (from the launch allowlist), computes 7 + 5 through accessibility and verifies the result.
# For a fully isolated run on a private virtual display, use demo/desktop_demo.sh instead.
set -eu
command -v opendive >/dev/null 2>&1 || { echo "opendive is not on PATH (see INSTALL in the README)" >&2; exit 3; }
unset OPENAI_API_KEY # demonstrate that nothing here needs credentials

opendive doctor || { echo "fix the items marked NOT above, then re-run" >&2; exit 3; }
opendive do "open calculator"           # allowlisted alias for galculator
sleep 1.5
opendive desk "target galculator"       # track only this application's windows
opendive find 'button 7'                # local spatial resolution with snapshot-bound refs
for b in 7 + 5 =; do
    opendive desk "act press button $b" # prints Done. only after the effect was observed
done
opendive desk 'find 12'                 # the display now reads 12
opendive run --target-title galculator "click AC"   # resolved locally: stats show "requests":0
