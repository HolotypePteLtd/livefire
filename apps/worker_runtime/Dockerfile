FROM rust:1-bookworm AS wasm
WORKDIR /src
COPY apps/worker_runtime/wasm_host/ ./
RUN cargo build --release --locked

FROM dart:stable AS runtime
WORKDIR /src/apps/worker_runtime
COPY packages/livefire /src/packages/livefire
COPY apps/worker_runtime/pubspec.* ./
RUN dart pub get
COPY apps/worker_runtime/lib ./lib
COPY apps/worker_runtime/bin ./bin
RUN dart compile exe bin/worker_runtime.dart -o /tmp/livefire-worker-runtime && \
    dart compile exe bin/worker_tool.dart -o /tmp/livefire-worker-tool

FROM debian:bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates libsqlite3-0 \
    && rm -rf /var/lib/apt/lists/* \
    && ln -s "$(dpkg-query -L libsqlite3-0 | grep '/libsqlite3[.]so[.]0$')" /usr/local/lib/libsqlite3.so \
    && ldconfig \
    && useradd --uid 10001 --no-create-home runtime && mkdir /data && chown runtime /data
COPY --from=wasm /src/target/release/livefire-wasm-host /usr/local/bin/livefire-wasm-host
COPY --from=runtime /tmp/livefire-worker-runtime /usr/local/bin/worker-runtime
COPY --from=runtime /tmp/livefire-worker-tool /usr/local/bin/worker-tool
USER runtime
ENV WORKER_DATA=/data WORKER_WASM_HOST=/usr/local/bin/livefire-wasm-host
EXPOSE 8080 8081
CMD ["worker-runtime"]
