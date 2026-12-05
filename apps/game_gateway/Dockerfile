FROM dart:stable AS build
WORKDIR /src
COPY tool/compile_js.dart tool/build_node_host.dart tool/
COPY packages/livefire packages/livefire
COPY packages/livefire_hosting packages/livefire_hosting
COPY packages/livefire_publishing packages/livefire_publishing
COPY apps/game_gateway/pubspec.* apps/game_gateway/
COPY apps/game_gateway/tool apps/game_gateway/tool
COPY apps/game_gateway/lib apps/game_gateway/lib
COPY apps/game_gateway/web apps/game_gateway/web
RUN dart apps/game_gateway/tool/build.dart

FROM node:24-bookworm-slim
COPY --from=build /src/apps/game_gateway/build/*.mjs /app/apps/game_gateway/build/
WORKDIR /app
COPY --from=build /src/apps/game_gateway/worker.mjs /src/apps/game_gateway/selfhost.mjs /app/apps/game_gateway/
COPY --from=build /src/apps/game_gateway/public apps/game_gateway/public
COPY apps/site/migrations/0003_asset_uploads.sql apps/site/migrations/
RUN mkdir /data && chown node:node /data
RUN chmod -R a+rX /app
USER node
ENV GAME_DATA=/data/games.sqlite3 LISTEN_HOST=0.0.0.0 PORT=8081
EXPOSE 8081
CMD ["node","apps/game_gateway/selfhost.mjs"]
