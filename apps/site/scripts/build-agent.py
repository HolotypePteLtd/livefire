"""Build and checksum standalone executables for shell-capable agent harnesses."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

site = Path(__file__).resolve().parents[1]
out = site / "dist/agents/publish"
out.mkdir(parents=True, exist_ok=True)
manifest = {}
publisher = os.environ.get("PUBLISHER_ORIGIN", "https://publish.example.com").rstrip("/")
gateway = os.environ.get("GAME_ORIGIN", "https://games.example.com").rstrip("/")
with tempfile.TemporaryDirectory() as tmp:
    for system in ("darwin", "linux", "windows"):
        for arch in ("arm64", "amd64"):
            platform = f"{system}-{arch}"
            name = "livefire-publish" + (".exe" if system == "windows" else "")
            exe = Path(tmp) / platform / name
            exe.parent.mkdir()
            subprocess.run(
                ["go", "build", "-mod=readonly", "-trimpath", "-buildvcs=false",
                 f"-ldflags=-s -w -buildid= -X main.origin={publisher} -X main.gateway={gateway}", "-o", exe, "."],
                cwd=site / "agents/publish", check=True,
                env={**os.environ, "GOOS": system, "GOARCH": arch, "CGO_ENABLED": "0"},
            )
            archive = f"livefire-publish-{platform}.zip"
            info = ZipInfo(name)
            info.create_system = 3
            info.external_attr = 0o100755 << 16
            with ZipFile(out / archive, "w") as bundle:
                bundle.writestr(info, exe.read_bytes(), compress_type=ZIP_DEFLATED)
            manifest[platform] = {
                "file": archive, "sha256": hashlib.sha256((out / archive).read_bytes()).hexdigest(),
            }
            print(platform, flush=True)
(out / "downloads.json").write_text(json.dumps(manifest, indent=2) + "\n")
