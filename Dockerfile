# syntax=docker/dockerfile:1

# Stage 1: Native cross-compile amneziawg-go (userspace daemon) without QEMU overhead
FROM --platform=$BUILDPLATFORM golang:1.24-bookworm AS go-builder
ARG TARGETOS
ARG TARGETARCH
ARG AWG_GO_REPO=https://github.com/amnezia-vpn/amneziawg-go.git
ARG AWG_GO_REF=v3.1.20261116
WORKDIR /src
RUN git clone --depth 1 --branch "${AWG_GO_REF}" "${AWG_GO_REPO}" . \
 && CGO_ENABLED=0 GOOS="${TARGETOS}" GOARCH="${TARGETARCH}" \
    go build -trimpath -ldflags="-s -w" -o /out/amneziawg-go . \
 && cp LICENSE /out/LICENSE.amneziawg-go

# Stage 2: Build amneziawg-tools (awg + awg-quick)
FROM debian:bookworm-slim AS tools-builder
ARG AWG_TOOLS_REPO=https://github.com/amnezia-vpn/amneziawg-tools.git
ARG AWG_TOOLS_REF=v3.1.20260812
RUN apt-get update && apt-get install -y --no-install-recommends \
    build-essential ca-certificates git \
 && rm -rf /var/lib/apt/lists/*
WORKDIR /src
RUN git clone --depth 1 --branch "${AWG_TOOLS_REF}" "${AWG_TOOLS_REPO}" . \
 && make -C src PREFIX=/usr WITH_WGQUICK=yes \
 && make -C src install DESTDIR=/out PREFIX=/usr WITH_WGQUICK=yes WITH_BASHCOMPLETION=no WITH_SYSTEMDUNITS=no \
 && cp COPYING /out/COPYING.amneziawg-tools

# Stage 3: Minimal Debian runtime with PiAWG CLI
FROM debian:bookworm-slim

LABEL org.opencontainers.image.title="PiAWG (Customized AmneziaWG)" \
      org.opencontainers.image.description="PiVPN-style AmneziaWG server and CLI (linux/amd64 + linux/arm64)" \
      org.opencontainers.image.licenses="MIT"

RUN apt-get update \
 && apt-get upgrade -y \
 && apt-get install -y --no-install-recommends \
    bash \
    bash-completion \
    bsdextrautils \
    ca-certificates \
    iproute2 \
    iptables \
    procps \
    python3 \
    qrencode \
    tzdata \
    util-linux \
 && rm -rf /var/lib/apt/lists/*

COPY --from=go-builder /out/amneziawg-go /usr/local/bin/amneziawg-go
COPY --from=go-builder /out/LICENSE.amneziawg-go /usr/share/doc/piawg/LICENSE.amneziawg-go
COPY --from=tools-builder /out/usr/bin/awg /usr/bin/awg
COPY --from=tools-builder /out/usr/bin/awg-quick /usr/bin/awg-quick
COPY --from=tools-builder /out/COPYING.amneziawg-tools /usr/share/doc/piawg/COPYING.amneziawg-tools
COPY LICENSE /usr/share/doc/piawg/LICENSE

COPY bin/piawg /usr/local/bin/piawg
COPY bin/piawg-stat /usr/local/bin/piawg-stat
COPY completions/piawg /etc/bash_completion.d/piawg
COPY docker/entrypoint.sh /usr/local/bin/piawg-entrypoint

RUN chmod 755 /usr/local/bin/amneziawg-go /usr/bin/awg /usr/bin/awg-quick \
              /usr/local/bin/piawg /usr/local/bin/piawg-stat /usr/local/bin/piawg-entrypoint \
 && python3 -c 'import pathlib, re, sys; p = pathlib.Path("/usr/bin/awg-quick"); pat = re.compile(r"(?m)^add_if\(\) \{\n(?:(?!^\}$).*\n)*?\tif ! cmd ip link add \"\$INTERFACE\" type amneziawg; then\n(?:(?!^\}$).*\n)*?\t\tcmd \"\$\{WG_QUICK_USERSPACE_IMPLEMENTATION:-amneziawg-go\}\" \"\$INTERFACE\"\n\tfi\n\}\n"); rep = "add_if() {\n\tcmd \"${WG_QUICK_USERSPACE_IMPLEMENTATION:-amneziawg-go}\" \"$INTERFACE\"\n}\n"; out, n = pat.subn(rep, p.read_text()); sys.exit(f"ERROR: add_if() patch failed ({n} matches)") if n != 1 else p.write_text(out)' \
 && chmod 644 /etc/bash_completion.d/piawg \
 && touch /etc/piawg-docker && chmod 644 /etc/piawg-docker \
 && echo '[ -f /etc/bash_completion.d/piawg ] && . /etc/bash_completion.d/piawg' >> /root/.bashrc

# Baseline environment defaults (runtime PIAWG_* defaults are applied in entrypoint.sh
# so explicit user overrides via .env / -e can be distinguished on container restarts)
ENV LANG=C.UTF-8 \
    TZ=UTC \
    PIAWG_IFACE=awg0

EXPOSE 443/udp
VOLUME ["/etc/amnezia/amneziawg"]

HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
  CMD awg show "${PIAWG_IFACE:-awg0}" >/dev/null 2>&1 || exit 1

ENTRYPOINT ["/usr/local/bin/piawg-entrypoint"]
