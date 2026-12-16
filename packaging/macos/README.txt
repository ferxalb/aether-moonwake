OpenDive — macOS Preview Release

  ./install.sh                       installs into ~/.local (use --prefix /usr/local with sudo for system-wide)
  opendive permissions               request Accessibility and Screen Recording access
  opendive doctor                    verify permissions, display, capture and accessibility
  opendive-update                    self-update to newer preview or stable releases
  ~/.local/share/opendive/uninstall.sh

Contents: bin/opendive, lib/libopendive.a + lib/libdive.a (C SDK), include/, lib/pkgconfig/opendive.pc.in,
share/doc/opendive (README, CHANGELOG, PRIVACY, SECURITY, CONTRIBUTING, LICENSE), share/opendive/examples,
BUILDINFO, install.sh, uninstall.sh.

Runtime requirements: macOS with Accessibility and Screen Recording permissions granted to your terminal or app.
Licensed under the Apache License 2.0 (LICENSE).
