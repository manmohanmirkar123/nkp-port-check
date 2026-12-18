# Generic "fake component" image: listens on the ports given in LISTEN_PORTS
# and drops the ports in BLOCK_PORTS (to simulate a firewall).
ARG BASE=debian:bookworm-slim
FROM ${BASE}
ARG INSTALL_PKGS=1
RUN if [ "$INSTALL_PKGS" = "1" ]; then \
      apt-get update && apt-get install -y --no-install-recommends \
        bash netcat-openbsd iptables iproute2 hostname dnsutils \
      && rm -rf /var/lib/apt/lists/*; \
    fi
COPY nkp-port-check.sh lab/entrypoint.sh /lab/
RUN chmod +x /lab/nkp-port-check.sh /lab/entrypoint.sh
ENTRYPOINT ["/lab/entrypoint.sh"]
