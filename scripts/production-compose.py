#!/usr/bin/env python3
"""Emit the production compose file with prebuilt images, without loading credentials."""
from pathlib import Path
import re
import sys

import yaml


class Revision(str):
    """Compose treats unquoted revisions like 21672e8 as scientific notation."""


yaml.SafeDumper.add_representer(
    Revision, lambda dumper, value: dumper.represent_scalar("tag:yaml.org,2002:str", str(value), style='"'))

revision = sys.argv[1]
if not re.fullmatch("[0-9a-f]{7,40}", revision):
    raise SystemExit("Expected a commit hash")

project = yaml.safe_load((Path(__file__).resolve().parents[1] / "docker-compose.yml").read_text())
services = project["services"]
for name in ("browser", "zayfetch", "zaymusic"):
    service = services[name]
    del service["build"]
    service["image"] = f"zaymusic-{name}:" + ("latest" if name == "browser" else revision)
    service["pull_policy"] = "never"

services["navidrome"]["volumes"] = ["./music:/music:z", "./navidrome:/data:z"]
services["zayfetch"]["environment"]["ZAYFETCH_WORKERS"] = "4"
services["zayfetch"]["volumes"] = [
    "./music:/music:z", "./navidrome:/nav-index:ro,z", "./zayfetch/data:/data:z",
]
services["browser"]["volumes"] = ["./browser/data:/data:z"]
services["browser"]["ports"] = ["127.0.0.1:6080:6080"]
services["zaymusic"]["ports"] = ["127.0.0.1:3847:3000"]
# Mount the directory so atomic replacements of source.json are visible immediately.
# Reports land on the host in ~/agent-reports/zaymusic (deploy root is ~/services/zaymusic).
services["zaymusic"]["volumes"] = [
    "./releases:/app/releases:ro,z",
    "../../agent-reports/zaymusic:/agent-reports:z",
]
services["zaymusic"]["environment"].update(
    BUILD_SHA=Revision(revision), PUBLIC_REMOTE_BROWSER_URL="https://fedora-server.tailfc5dc.ts.net:8446/vnc.html")
print(yaml.safe_dump(project, sort_keys=False))
