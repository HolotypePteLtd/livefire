FROM dart:stable AS build
WORKDIR /src
COPY tool/compile_js.dart tool/
COPY packages/livefire packages/livefire
COPY packages/livefire_publishing packages/livefire_publishing
COPY apps/game_gateway/pubspec.* apps/game_gateway/
COPY apps/game_gateway/tool apps/game_gateway/tool
COPY apps/game_gateway/lib apps/game_gateway/lib
COPY apps/game_gateway/web apps/game_gateway/web
RUN dart apps/game_gateway/tool/build.dart

FROM node:24-bookworm-slim
COPY --from=build /src/apps/game_gateway/build/release_rules.mjs /app/apps/game_gateway/build/
WORKDIR /app
COPY apps/game_gateway/selfhost.mjs apps/game_gateway/worker.mjs apps/game_gateway/public-fetch.mjs apps/game_gateway/archive.mjs apps/game_gateway/takedown.mjs apps/game_gateway/
COPY apps/game_gateway/agent.mjs apps/game_gateway/identity.mjs apps/game_gateway/invoke.mjs apps/game_gateway/manifest.mjs apps/game_gateway/player.mjs apps/game_gateway/room.mjs apps/game_gateway/hosting-config.mjs apps/game_gateway/
COPY --from=build /src/apps/game_gateway/public apps/game_gateway/public
COPY apps/site/lib/asset-identity.mjs apps/site/lib/game-assets.mjs apps/site/lib/
COPY apps/site/migrations/0003_asset_uploads.sql apps/site/migrations/
RUN mkdir /data && chown node:node /data
RUN chmod -R a+rX /app
USER node
ENV GAME_DATA=/data/games.sqlite3 LISTEN_HOST=0.0.0.0 PORT=8081
EXPOSE 8081
CMD ["node","apps/game_gateway/selfhost.mjs"]
