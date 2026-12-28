FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive
ARG ZELLIJ_VERSION=v0.46.2

RUN apt-get update && apt-get install -y --no-install-recommends \
    openssh-server \
    tmux \
    socat \
    python3 \
    curl \
    ca-certificates \
    bash \
    util-linux \
    procps \
    && curl -fsSL "https://github.com/zellij-org/zellij/releases/download/${ZELLIJ_VERSION}/zellij-x86_64-unknown-linux-musl.tar.gz" \
       | tar -xz -C /usr/local/bin zellij \
    && chmod +x /usr/local/bin/zellij \
    && apt-get purge -y curl \
    && apt-get autoremove -y \
    && rm -rf /var/lib/apt/lists/* \
    && mkdir -p /run/sshd

RUN useradd -m -s /bin/bash demo \
    && mkdir -p /home/demo/.config/zellij /home/demo/walkthrough \
    && chown -R demo:demo /home/demo

COPY entrypoint.sh /usr/local/bin/demo-entrypoint.sh
RUN chmod +x /usr/local/bin/demo-entrypoint.sh

EXPOSE 2222
ENTRYPOINT ["/usr/local/bin/demo-entrypoint.sh"]
