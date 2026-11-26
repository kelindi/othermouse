#!/bin/sh
# Starts a throwaway X11 desktop session (Xvfb :99, openbox, session D-Bus, AT-SPI) and runs "$@" inside it.
set -e
export DISPLAY=:99 XDG_RUNTIME_DIR=/tmp/xdg-$(id -u) NO_AT_BRIDGE=0 GTK_A11Y=atspi
mkdir -p "$XDG_RUNTIME_DIR" && chmod 700 "$XDG_RUNTIME_DIR"
Xvfb :99 -screen 0 1280x800x24 -nolisten tcp >/tmp/xvfb.log 2>&1 &
for i in $(seq 50); do xdpyinfo >/dev/null 2>&1 && break; sleep 0.1; done
exec dbus-run-session -- sh -c '
  openbox >/tmp/openbox.log 2>&1 &
  /usr/libexec/at-spi-bus-launcher --launch-immediately >/tmp/atspi.log 2>&1 &
  sleep 1
  exec "$@"' sh "$@"
