AETHER Moonwake — macOS Preview Release

  Moonwake.app                       the application: open it from Finder; no terminal needed (welcome, Settings, menu bar)
  ./install.sh                       installs into ~/.local, and Moonwake.app into ~/Applications (Spotlight, Launchpad)
                                     --app-dir <dir> picks another folder; --prefix /usr/local with sudo for system-wide
  moonwake permissions               grant Accessibility and Screen Recording to AETHER Moonwake (guided, waits for you)
  moonwake permissions status        check the permissions without prompting
  moonwake doctor                    verify permissions, display, capture and accessibility
  moonwake-update                    self-update to newer preview or stable releases
  ~/.local/share/moonwake/uninstall.sh

Contents: Moonwake.app (signed; bin/moonwake links to its executable), lib/libmoonwake.a + lib/libmoonwake_core.a (C SDK),
include/, lib/pkgconfig/moonwake.pc.in, share/doc/moonwake (README, CHANGELOG, PRIVACY, SECURITY, CONTRIBUTING,
LICENSE), share/moonwake/examples, BUILDINFO, install.sh, uninstall.sh.

Runtime requirements: macOS 15 or later. Accessibility and Screen Recording are granted to "AETHER Moonwake" itself, not
to your terminal or MCP client.
Licensed under the Apache License 2.0 (LICENSE).
