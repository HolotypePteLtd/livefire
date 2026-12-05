"""Compile the publisher page: the SDK's hub publish path as browser JS."""

import argparse
import json
import os
import re
from urllib.parse import urlsplit
import shutil
import subprocess
from pathlib import Path

PACKAGE = Path(__file__).resolve().parents[1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--offline", action="store_true")
    parser.add_argument(
        "--output",
        type=Path,
        default=PACKAGE / "build/web",
        help="Directory for the static publisher",
    )
    parser.add_argument("--gateway-origin", default=os.environ.get("GAME_ORIGIN"))
    parser.add_argument("--asset-did", default=os.environ.get("ASSET_DID"))
    parser.add_argument(
        "--publisher-origin", default=os.environ.get("PUBLISHER_ORIGIN")
    )
    parser.add_argument("--node-origin", default=os.environ.get("ASSET_NODE_ORIGIN"))
    parser.add_argument("--pds-origin", default=os.environ.get("ASSET_PDS_ORIGIN"))
    args = parser.parse_args()
    if any(
        [
            args.gateway_origin,
            args.asset_did,
            args.publisher_origin,
            args.node_origin,
            args.pds_origin,
        ]
    ) and not all(
        [
            args.gateway_origin,
            args.asset_did,
            args.publisher_origin,
            args.node_origin,
            args.pds_origin,
        ]
    ):
        parser.error(
            "Set the game, publisher, node and PDS origins and the asset DID together."
        )
    for address in filter(
        None, (args.publisher_origin, args.node_origin, args.pds_origin)
    ):
        u = urlsplit(address)
        if (
            u.scheme != "https"
            or not u.hostname
            or u.username
            or u.password
            or u.query
            or u.fragment
            or u.path not in ("", "/")
        ):
            parser.error("Use an HTTPS origin without a path.")
    if bool(args.gateway_origin) != bool(args.asset_did):
        parser.error(
            "Set both --gateway-origin and --asset-did for an independent host."
        )
    if args.gateway_origin:
        url = urlsplit(args.gateway_origin)
        if (
            url.scheme != "https"
            or not url.hostname
            or url.username
            or url.password
            or url.path not in ("", "/")
            or url.query
            or url.fragment
        ):
            parser.error("Provide an HTTPS gateway origin.")
        if not re.fullmatch(r"did:(plc:[a-z2-7]{24}|web:[a-z0-9.-]+)", args.asset_did):
            parser.error("Invalid asset DID.")
    subprocess.run(
        ["dart", "pub", "get", *(["--offline"] if args.offline else [])],
        cwd=PACKAGE,
        check=True,
    )
    dest = args.output.resolve()
    dest.mkdir(parents=True, exist_ok=True)
    subprocess.run(
        [
            "dart",
            "compile",
            "js",
            "-O2",
            "--no-source-maps",
            *(
                ["-DHUB_NODE=" + args.node_origin.rstrip("/")]
                if args.node_origin
                else []
            ),
            *(
                [
                    "-DHUB_GATEWAY=" + args.gateway_origin.rstrip("/"),
                    "-DHUB_ASSET_DID=" + args.asset_did,
                ]
                if args.gateway_origin
                else []
            ),
            *(["-DHUB_PDS=" + args.pds_origin.rstrip("/")] if args.pds_origin else []),
            "lib/publisher.dart",
            "-o",
            str(dest / "publisher.dart.js"),
        ],
        cwd=PACKAGE,
        check=True,
    )
    (dest / "publisher.dart.js.deps").unlink(missing_ok=True)
    shutil.copytree(PACKAGE / "web", dest, dirs_exist_ok=True)
    if args.publisher_origin:
        if args.publisher_origin.rstrip("/") == args.gateway_origin.rstrip("/"):
            parser.error("Use separate publisher and game origins.")
        meta = dest / "oauth-client.json"
        public = json.loads(meta.read_text())
        base = args.publisher_origin.rstrip("/") + "/publish/"
        public.update(
            client_uri=base, client_id=base + "oauth-client.json", redirect_uris=[base]
        )
        meta.write_text(json.dumps(public, indent=2) + "\n")
    shutil.copy2(PACKAGE.parents[1] / "docs/worker-abi.md", dest / "worker-guide.md")
    for obsolete in (
        "account.js",
        "editor.js",
        "hosting-config.mjs",
        "manifest.mjs",
        "upload.mjs",
        "asset-upload.mjs",
        "identity.mjs",
        "publishing.mjs",
        "worker-abi.mjs",
        "release-download.mjs",
        "zip.mjs",
    ):
        (dest / obsolete).unlink(missing_ok=True)
    subprocess.run(
        [
            "npm",
            "ci",
            "--no-audit",
            "--no-fund",
            *(["--offline"] if args.offline else []),
        ],
        cwd=PACKAGE,
        check=True,
    )
    subprocess.run(
        [
            str(PACKAGE / "node_modules/.bin/esbuild"),
            "--sourcefile=oauth-vendor.js",
            "--bundle",
            "--format=esm",
            "--minify",
            "--outfile=" + str(dest / "oauth.mjs"),
        ],
        cwd=PACKAGE,
        input=(
            'import { BrowserOAuthClient } from "@atproto/oauth-client-browser";\n'
            "globalThis.livefireBrowserOAuthClient = BrowserOAuthClient;\n"
        ),
        text=True,
        check=True,
    )
    print(dest)


if __name__ == "__main__":
    main()
