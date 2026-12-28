FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
    openssh-server \
    tmux \
    socat \
    python3 \
    vim-tiny \
    nano \
    bash \
    ca-certificates \
    util-linux \
    procps \
    && rm -rf /var/lib/apt/lists/* \
    && mkdir -p /run/sshd

RUN useradd -m -s /bin/bash qa && \
    echo 'qa:zjm-qa-pass' | chpasswd && \
    mkdir -p /home/qa/.ssh /home/qa/.config/zellij /home/qa/.cache /home/qa/work && \
    chown -R qa:qa /home/qa && \
    chmod 700 /home/qa/.ssh
COPY zellij /usr/local/bin/zellij
RUN chmod +x /usr/local/bin/zellij

COPY entrypoint.sh /usr/local/bin/qa-entrypoint.sh
RUN chmod +x /usr/local/bin/qa-entrypoint.sh

EXPOSE 2222
ENTRYPOINT ["/usr/local/bin/qa-entrypoint.sh"]
