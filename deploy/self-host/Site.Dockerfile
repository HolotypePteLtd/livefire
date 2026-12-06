FROM dart:stable AS build
WORKDIR /src
COPY docs /src/docs
COPY tool/compile_js.dart tool/build_files.dart /src/tool/
COPY packages/livefire /src/packages/livefire
COPY packages/livefire_hosting /src/packages/livefire_hosting
COPY packages/livefire_publishing /src/packages/livefire_publishing
COPY apps/site /src/apps/site
ARG PUBLISHER_ORIGIN
ARG GAME_ORIGIN
ARG ASSET_NODE_ORIGIN
ARG ASSET_PDS_ORIGIN
ARG ASSET_DID
WORKDIR /src/apps/site
RUN dart pub get && \
    (cd publisher && dart pub get) && \
    PUBLISHER_ORIGIN="$PUBLISHER_ORIGIN" \
    GAME_ORIGIN="$GAME_ORIGIN" \
    ASSET_NODE_ORIGIN="$ASSET_NODE_ORIGIN" \
    ASSET_PDS_ORIGIN="$ASSET_PDS_ORIGIN" \
    ASSET_DID="$ASSET_DID" \
    dart run tool/build_site.dart --offline && \
    dart compile exe bin/site.dart -o /tmp/livefire-site

FROM debian:bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates libsqlite3-0 \
    && rm -rf /var/lib/apt/lists/* \
    && ln -s "$(dpkg-query -L libsqlite3-0 | grep '/libsqlite3[.]so[.]0$')" /usr/local/lib/libsqlite3.so \
    && ldconfig \
    && useradd --system --uid 10001 --no-create-home site && mkdir -p /data /app && chown -R site:site /data /app
COPY --from=build /tmp/livefire-site /usr/local/bin/livefire-site
COPY --from=build /src/apps/site/public /app/public
COPY --from=build /src/apps/site/content /app/content
COPY --from=build /src/apps/site/migrations /app/migrations
USER site
WORKDIR /app
ENV SITE_DATA=/data/publishers.sqlite3 SITE_PUBLIC_DIR=/app/public SITE_DOCS_DIR=/app/content/docs SITE_MIGRATIONS_DIR=/app/migrations LISTEN_HOST=0.0.0.0 PORT=8082
EXPOSE 8082
CMD ["livefire-site"]
