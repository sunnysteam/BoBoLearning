# syntax=docker/dockerfile:1.7

FROM rust:1.98.0-bookworm AS builder
WORKDIR /workspace/Service

COPY Service/Cargo.toml Service/Cargo.lock ./
COPY Service/src ./src
RUN cargo build --release --locked

FROM debian:bookworm-slim AS runtime

RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    rm -f /etc/apt/apt.conf.d/docker-clean \
    && apt-get -o Acquire::Retries=5 update \
    && install_succeeded=0 \
    && for attempt in 1 2 3; do \
        if DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::Retries=5 install \
            --yes --no-install-recommends --fix-missing ca-certificates curl; then \
            install_succeeded=1; \
            break; \
        fi; \
        if [ "${attempt}" -lt 3 ]; then \
            echo "依赖下载失败，准备进行第 $((attempt + 1)) 次尝试"; \
            sleep $((attempt * 2)); \
        fi; \
    done \
    && test "${install_succeeded}" = "1" \
    && groupadd --system --gid 10001 bobo \
    && useradd --system --uid 10001 --gid bobo --home-dir /nonexistent --shell /usr/sbin/nologin bobo \
    && mkdir --parents /app/quark-auth /app/data /app/updates \
    && chown --recursive bobo:bobo /app

COPY --from=builder --chown=bobo:bobo \
    /workspace/Service/target/release/bobo_learning_service /app/bobo-learning-service

ENV BOBO_BIND=0.0.0.0:8080 \
    BOBO_DATABASE_PATH=/app/data/bobo.db \
    BOBO_INITIAL_USERNAME=yxb \
    BOBO_SESSION_DAYS=180 \
    BOBO_CORS_ORIGINS=http://localhost:5170,http://127.0.0.1:5170 \
    BOBO_UPDATE_DIR=/app/updates \
    RUST_LOG=bobo_learning_service=info

USER 10001:10001
EXPOSE 8080

ENTRYPOINT ["/app/bobo-learning-service"]
