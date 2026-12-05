# Build the static docs site (landing + Starlight docs + agent endpoints).
#
# IMPORTANT: the build context must be the REPOSITORY ROOT, not apps/site/ —
# docker-compose.yml sets `context: .` — because the docs pages markdown-
# import ../../docs/*.md and the spec cross-check reads ../../packages/... during
# `npm run build`. (The root .dockerignore excludes docs/, so this Dockerfile
# uses its own companion ignore file, apps/site/Dockerfile.dockerignore.)

FROM node:24-alpine AS build
WORKDIR /src/apps/site

# Dependencies first for layer caching (lockfile is committed).
COPY apps/site/package.json apps/site/package-lock.json ./
RUN npm ci

# Site sources, plus the repository documents and protocol sources the build
# consumes (markdown imports + the build-time spec cross-check).
COPY apps/site/ ./
COPY docs/ /src/docs/
COPY packages/livefire/lib/src/ /src/packages/livefire/lib/src/
COPY packages/livefire_server/lib/src/relay_authority.dart /src/packages/livefire_server/lib/src/
COPY packages/livefire_server/lib/src/movement_authority.dart /src/packages/livefire_server/lib/src/

RUN npm run build

# One-shot publisher: copies the built dist/ into the shared volume so Caddy
# can serve it (compose marks this service service_completed_successfully).
FROM alpine:3.21
COPY --from=build /src/apps/site/dist /site
CMD ["sh", "-c", "rm -rf /srv/site && mkdir -p /srv/site && cp -r /site/. /srv/site/"]
