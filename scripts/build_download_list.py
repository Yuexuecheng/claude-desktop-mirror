import json
from pathlib import Path


target = json.loads(Path("target.json").read_text(encoding="utf-8"))
rows = []

for platform, item in target["code_platforms"].items():
    architecture = platform.replace("-", "-", 1)
    filename = f"claude-{architecture}-{target['code_version']}.zst"
    rows.append((filename, item["url"], item["checksum"]))

for name, item in target["vm"]["files"].items():
    rows.append((item["filename"], item["url"], item["checksum"]))

Path("downloads.tsv").write_text(
    "".join(f"{filename}\t{url}\t{checksum}\n" for filename, url, checksum in rows),
    encoding="utf-8",
)
Path("SHA256SUMS.txt").write_text(
    "".join(f"{checksum}  {filename}\n" for filename, _, checksum in rows),
    encoding="utf-8",
)
