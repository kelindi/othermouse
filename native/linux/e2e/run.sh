#!/bin/sh
# Linux verification in a throwaway X11 desktop (Xvfb + openbox + gedit + AT-SPI), from the repo root:
#   native/linux/e2e/run.sh
# Builds the image `tcu-linux-e2e`, copies the checkout (without node_modules/target) into the container, then runs
# `cargo test`, a release build of the driver, a Linux `pnpm install`, the Linux unit tests and the TCU_E2E=1 gedit run.
# Extra args replace the default command, e.g. `native/linux/e2e/run.sh sh` for a shell inside the session.
set -e
docker build -q -t tcu-linux-e2e "$(dirname "$0")" >/dev/null
CMD='set -e
  mkdir /tmp/tcu && tar -C /repo --exclude=node_modules --exclude=target --exclude=dist -cf - . | tar -C /tmp/tcu -xf -
  cd /tmp/tcu
  cargo test --manifest-path native/linux/Cargo.toml
  cargo build --release --manifest-path native/linux/Cargo.toml
  npx -y pnpm@10.29.3 install --frozen-lockfile >/dev/null
  TCU_E2E=1 TCU_LINUX_DRIVER=/tmp/tcu/native/linux/target/release/tcu-linux-driver \
    npx -y pnpm@10.29.3 vitest run packages/cua/src/host/linux packages/cua/src/kernel/linux'
if [ $# -gt 0 ]; then CMD="$*"; fi
exec docker run --rm ${TCU_E2E_DOCKER_ARGS:-} -v "$PWD":/repo:ro tcu-linux-e2e sh -c "$CMD"
