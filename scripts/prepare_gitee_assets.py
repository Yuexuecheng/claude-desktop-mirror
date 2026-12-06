import argparse
import hashlib
import json
import shutil
from pathlib import Path


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as source:
        while chunk := source.read(4 * 1024 * 1024):
            digest.update(chunk)
    return digest.hexdigest()


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--source", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--tag", required=True)
    parser.add_argument("--chunk-size", type=int, default=64 * 1024 * 1024)
    args = parser.parse_args()

    args.output.mkdir(parents=True, exist_ok=True)
    manifest = {"version": 1, "tag": args.tag, "files": {}}

    for source in sorted(args.source.iterdir()):
        if not source.is_file():
            continue
        whole_checksum = sha256(source)
        parts = []
        if source.stat().st_size <= args.chunk_size:
            shutil.copy2(source, args.output / source.name)
            parts.append(
                {
                    "name": source.name,
                    "checksum": whole_checksum,
                    "size": source.stat().st_size,
                }
            )
        else:
            with source.open("rb") as stream:
                index = 0
                while block := stream.read(args.chunk_size):
                    part_name = f"{source.name}.part{index:03d}"
                    part_path = args.output / part_name
                    part_path.write_bytes(block)
                    parts.append(
                        {
                            "name": part_name,
                            "checksum": hashlib.sha256(block).hexdigest(),
                            "size": len(block),
                        }
                    )
                    index += 1

        manifest["files"][source.name] = {
            "checksum": whole_checksum,
            "size": source.stat().st_size,
            "parts": parts,
        }

    (args.output / "gitee-manifest.json").write_text(
        json.dumps(manifest, ensure_ascii=False, indent=2) + "\n",
        encoding="utf-8",
    )
    print(json.dumps(manifest, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
