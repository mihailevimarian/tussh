# Test environment: an isolated tmux server that cannot reach the host's.
FROM ubuntu:24.04
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      tmux jq bats shellcheck git bash util-linux procps ca-certificates \
 && rm -rf /var/lib/apt/lists/*
ENV HOME=/tmp/home LANG=C.UTF-8
RUN mkdir -p /tmp/home && chmod 1777 /tmp/home
WORKDIR /work
CMD ["sleep", "infinity"]
