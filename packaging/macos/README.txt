OpenDive — macOS Preview Release

  ./install.sh                       installs into ~/.local (use --prefix /usr/local with sudo for system-wide)
  opendive permissions               grant Accessibility and Screen Recording to OpenDive (guided, waits for you)
  opendive permissions status        check the permissions without prompting
  opendive doctor                    verify permissions, display, capture and accessibility
  opendive-update                    self-update to newer preview or stable releases
  ~/.local/share/opendive/uninstall.sh

Contents: OpenDive.app (signed; bin/opendive links to its executable), lib/libopendive.a + lib/libdive.a (C SDK),
include/, lib/pkgconfig/opendive.pc.in, share/doc/opendive (README, CHANGELOG, PRIVACY, SECURITY, CONTRIBUTING,
LICENSE), share/opendive/examples, BUILDINFO, install.sh, uninstall.sh.

Runtime requirements: macOS 15 or later. Accessibility and Screen Recording are granted to "OpenDive" itself, not
to your terminal or MCP client.
Licensed under the Apache License 2.0 (LICENSE).
