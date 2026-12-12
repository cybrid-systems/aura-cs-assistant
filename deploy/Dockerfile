# Production image: Aura nightly runtime + this project. Runs non-root.
FROM debian:bookworm-slim AS base
ARG TARGETARCH
ARG AURA_VERSION=nightly
RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl tar xz-utils libstdc++6 libgomp1 postgresql-client \
    && rm -rf /var/lib/apt/lists/*
RUN case "${TARGETARCH:-arm64}" in amd64) A=x86_64 ;; *) A=arm64 ;; esac \
    && mkdir -p /opt/aura \
    && curl -fsSL "https://github.com/cybrid-systems/aura/releases/download/${AURA_VERSION}/aura-nightly-linux-${A}.tar.gz" \
       | tar -xz -C /opt/aura --strip-components=1 \
    && ln -sf /opt/aura/bin/aura /usr/local/bin/aura
RUN useradd --system --uid 10001 --create-home --home-dir /home/cs cs \
    && mkdir -p /app/out && chown -R cs:cs /app
WORKDIR /app
COPY . /app
RUN chown -R cs:cs /app/out
ENV GLIBC_TUNABLES=glibc.pthread.stack_cache_size=0 \
    AURA_PATH=/app/vendor \
    AURA_PKG_PROJECT=/app \
    CS_HTTP_PORT=8080 \
    CS_METRICS_PORT=9090 \
    LLM_MODEL=deepseek-flash \
    CS_LOG_JSON=1
USER cs
EXPOSE 8080
ENTRYPOINT ["/opt/aura/bin/aura", "run", "--preset", "prod", "--grant", "mutate:rebind,network,ffi"]
