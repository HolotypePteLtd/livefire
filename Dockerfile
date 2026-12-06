# Rooms node image: one process serving the control plane (/v1/*) and the
# data plane (/play/<roomKey>) on one port, behind a reverse proxy for TLS.
#
# Build:
#   docker build -t rooms-node .
#
# Build the Dart node and run it as an unprivileged user.

FROM dart:stable AS build

WORKDIR /app
COPY packages/livefire ./packages/livefire
COPY packages/livefire_publishing ./packages/livefire_publishing
COPY packages/livefire_server ./packages/livefire_server
COPY apps/livefire_node ./apps/livefire_node

WORKDIR /app/apps/livefire_node
RUN dart pub get
RUN dart build cli -o /tmp/out

# --- Runtime ---------------------------------------------------------------

FROM debian:bookworm-slim

RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl libsqlite3-0 libstdc++6 \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --system --uid 10001 --home /nonexistent rooms \
    && mkdir -p /var/lib/rooms /etc/rooms \
    && chown -R rooms:rooms /var/lib/rooms

COPY --from=build /tmp/out/bundle/ /app/
RUN chmod +x /app/bin/node

USER rooms
WORKDIR /app
EXPOSE 8787
VOLUME /var/lib/rooms

# Unauthenticated control-plane pings answer 401; that proves the listener
# (and the store) is alive without a valid key.
HEALTHCHECK --interval=30s --timeout=3s --start-period=5s --retries=3 \
  CMD curl -s -o /dev/null -w "%{http_code}" \
        -H "Authorization: Bearer healthcheck" \
        http://127.0.0.1:8787/v1/rooms | grep -q 401

ENTRYPOINT ["/app/bin/node"]
CMD ["--config", "/etc/rooms/node.json"]
