# Deploy a Livefire Node with Coolify

Use the repository root as the build context and this directory’s
`docker-compose.yml` as the Compose file. Configure a domain for the
`rooms-node` service on container port 8787. Put the node config and OAuth
JWK at the host paths in the Compose file. The SQLite data stays in
the `rooms-data` volume.

For a complete installation with the browser publisher, game gateway,
PDS, and worker runtime, see [the self-hosting example](../self-host/README.md).
