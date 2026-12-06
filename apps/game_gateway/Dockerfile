FROM dart:stable AS build
WORKDIR /src
COPY tool/compile_js.dart tool/
COPY packages/livefire packages/livefire
COPY packages/livefire_hosting packages/livefire_hosting
COPY packages/livefire_publishing packages/livefire_publishing
COPY apps/game_gateway apps/game_gateway
WORKDIR /src/apps/game_gateway
RUN dart pub get && \
    dart tool/build.dart --offline && \
    dart compile exe bin/game_gateway.dart -o /tmp/livefire-game-gateway && \
    dart compile exe bin/takedown.dart -o /tmp/livefire-takedown

FROM debian:bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates libsqlite3-0 \
    && rm -rf /var/lib/apt/lists/* \
    && ln -s "$(dpkg-query -L libsqlite3-0 | grep '/libsqlite3[.]so[.]0$')" /usr/local/lib/libsqlite3.so \
    && ldconfig \
    && useradd --system --uid 10001 --no-create-home gateway && mkdir -p /data /app/public && chown -R gateway:gateway /data /app
COPY --from=build /tmp/livefire-game-gateway /usr/local/bin/livefire-game-gateway
COPY --from=build /tmp/livefire-takedown /usr/local/bin/livefire-takedown
COPY --from=build /src/apps/game_gateway/public /app/public
USER gateway
WORKDIR /app
ENV GAME_DATA=/data/games.sqlite3 GAME_PUBLIC_DIR=/app/public LISTEN_HOST=0.0.0.0 PORT=8081
EXPOSE 8081
CMD ["livefire-game-gateway"]
