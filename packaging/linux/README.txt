OpenDive — Linux x86_64 Research Preview

  ./install.sh                       installs into ~/.local (use --prefix /usr/local with sudo for system-wide)
  opendive doctor                    checks display, accessibility and capture
  ~/.local/share/opendive/demo/desktop_demo.sh
                                     self-contained demo on a private virtual display; no API key
  ~/.local/share/opendive/uninstall.sh

Contents: bin/opendive, lib/libopendive.a + lib/libdive.a (C SDK), include/, lib/pkgconfig/opendive.pc.in,
share/doc/opendive (README, CHANGELOG, PRIVACY, SECURITY, CONTRIBUTING, LICENSE), share/opendive/examples,
share/opendive/demo, BUILDINFO.

Runtime requirements: an X11 or XWayland session, a D-Bus session bus, at-spi2-core, and the shared libraries listed
in DEPENDENCIES.txt (published next to the archive). Native Wayland without XWayland is not supported for control.
Licensed under the Apache License 2.0 (LICENSE).
