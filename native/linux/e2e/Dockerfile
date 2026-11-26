# Linux E2E image for the tcu driver: Xvfb + openbox (EWMH) + gedit (GTK3, AT-SPI) + dbus + Node 22 + Rust.
# Build: docker build -t tcu-linux-e2e native/linux/e2e   Run: see native/linux/e2e/run.sh
FROM rust:1-slim-trixie
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      xvfb openbox gedit at-spi2-core dbus dbus-x11 fonts-dejavu-core x11-utils curl xz-utils ca-certificates \
    && rm -rf /var/lib/apt/lists/*
RUN arch=$(dpkg --print-architecture | sed 's/amd64/x64/') \
    && curl -fsSL "https://nodejs.org/dist/v22.12.0/node-v22.12.0-linux-${arch}.tar.xz" | tar -xJ -C /usr/local --strip-components=1
RUN useradd -m tester
COPY session.sh /usr/local/bin/tcu-session
RUN chmod +x /usr/local/bin/tcu-session
USER tester
ENV CARGO_HOME=/home/tester/.cargo
ENTRYPOINT ["/usr/local/bin/tcu-session"]
