FROM dart:stable AS dart

FROM node:24-bookworm-slim AS build
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates git \
    && rm -rf /var/lib/apt/lists/*
COPY --from=dart /usr/lib/dart /usr/lib/dart
ENV PATH=/usr/lib/dart/bin:$PATH
WORKDIR /src/apps/site
COPY apps/site/package*.json ./
RUN npm ci
COPY docs /src/docs
COPY tool/compile_js.dart tool/build_node_host.dart tool/build_files.dart /src/tool/
COPY packages /src/packages
COPY apps/site ./
COPY apps/publisher /src/apps/publisher
COPY apps/cli /src/apps/cli
COPY apps/game_gateway/pubspec.* /src/apps/game_gateway/
COPY apps/game_gateway/tool /src/apps/game_gateway/tool
COPY apps/game_gateway/lib /src/apps/game_gateway/lib
COPY apps/game_gateway/web /src/apps/game_gateway/web
ARG PUBLISHER_ORIGIN
ARG GAME_ORIGIN
ARG ASSET_NODE_ORIGIN
ARG ASSET_PDS_ORIGIN
ARG ASSET_DID
RUN npm run build:pages

FROM node:24-bookworm-slim
WORKDIR /app
COPY --from=build /src/apps/site/dist apps/site/dist
COPY --from=build /src/apps/game_gateway/build/*.mjs apps/game_gateway/build/
COPY --from=build /src/apps/site/selfhost.mjs apps/site/
COPY apps/site/package.json apps/site/
COPY --from=build /src/apps/site/build/*.mjs apps/site/build/
COPY apps/site/migrations apps/site/migrations/
RUN chmod -R a+rX /app && mkdir /data && chown node:node /data
USER node
ENV SITE_DATA=/data/publishers.sqlite3 LISTEN_HOST=0.0.0.0 PORT=8082
EXPOSE 8082
CMD ["node", "apps/site/selfhost.mjs"]
