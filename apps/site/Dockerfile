# Build the static docs site (landing + Starlight docs + agent endpoints).
#
# IMPORTANT: the build context must be the REPOSITORY ROOT, not apps/site/ —
# docker-compose.yml sets `context: .` — because the docs pages markdown-
# import ../../docs/*.md and the spec cross-check reads ../../packages/... during
# `npm run build`. (The root .dockerignore excludes docs/, so this Dockerfile
# uses its own companion ignore file, apps/site/Dockerfile.dockerignore.)

FROM dart:stable AS dart
FROM node:24-bookworm-slim AS build
COPY --from=dart /usr/lib/dart /usr/lib/dart
ENV PATH=/usr/lib/dart/bin:$PATH
WORKDIR /src/apps/site

# Dependencies first for layer caching (lockfile is committed).
COPY apps/site/package.json apps/site/package-lock.json ./
RUN npm ci

# Site sources, plus the repository documents and protocol sources the build
# consumes (markdown imports + the build-time spec cross-check).
COPY apps/site/ ./
COPY docs/ /src/docs/
COPY tool/compile_js.dart tool/build_files.dart /src/tool/
COPY packages/livefire/ /src/packages/livefire/
COPY packages/livefire_hosting/ /src/packages/livefire_hosting/
COPY packages/livefire_publishing/ /src/packages/livefire_publishing/
COPY packages/livefire_server/lib/src/relay_authority.dart /src/packages/livefire_server/lib/src/
COPY packages/livefire_server/lib/src/movement_authority.dart /src/packages/livefire_server/lib/src/

RUN npm run build

# One-shot publisher: copies the built dist/ into the shared volume so Caddy
# can serve it (compose marks this service service_completed_successfully).
FROM alpine:3.21
COPY --from=build /src/apps/site/dist /site
CMD ["sh", "-c", "rm -rf /srv/site && mkdir -p /srv/site && cp -r /site/. /srv/site/"]
