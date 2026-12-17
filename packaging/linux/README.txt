AETHER Moonwake — Linux x86_64 Research Preview

  ./install.sh                       installs into ~/.local (use --prefix /usr/local with sudo for system-wide)
  moonwake doctor                    checks display, accessibility and capture
  ~/.local/share/moonwake/demo/desktop_demo.sh
                                     self-contained demo on a private virtual display; no API key
  ~/.local/share/moonwake/uninstall.sh

Contents: bin/moonwake, lib/libmoonwake.a + lib/libmoonwake_core.a (C SDK), include/, lib/pkgconfig/moonwake.pc.in,
share/doc/moonwake (README, CHANGELOG, PRIVACY, SECURITY, CONTRIBUTING, LICENSE), share/moonwake/examples,
share/moonwake/demo, BUILDINFO.

Runtime requirements: an X11 or XWayland session, a D-Bus session bus, at-spi2-core, and the shared libraries listed
in DEPENDENCIES.txt (published next to the archive). Native Wayland without XWayland is not supported for control.
Licensed under the Apache License 2.0 (LICENSE).
