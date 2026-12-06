import argparse
import hashlib
import json
import shutil
from pathlib import Path


MANIFEST_NAME = "gitee-manifest-v2.json"


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as source:
        while block := source.read(4 * 1024 * 1024):
            digest.update(block)
    return digest.hexdigest()


def copy_if_needed(source: Path, destination: Path, checksum: str) -> None:
    if destination.exists() and destination.stat().st_size == source.stat().st_size:
        if sha256(destination) == checksum:
            return
    shutil.copy2(source, destination)


def write_part(path: Path, data: bytes, checksum: str) -> None:
    if path.exists() and path.stat().st_size == len(data) and sha256(path) == checksum:
        return
    path.write_bytes(data)


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--source", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--tag", required=True)
    parser.add_argument("--chunk-size", type=int, default=32 * 1024 * 1024)
    parser.add_argument("--max-release-bytes", type=int, default=1_030_000_000)
    args = parser.parse_args()

    args.output.mkdir(parents=True, exist_ok=True)
    groups = {"main": {"tag": args.tag}}
    manifest = {
        "version": 2,
        "tag": args.tag,
        "manifest": MANIFEST_NAME,
        "groups": groups,
        "files": {},
    }

    source_files = sorted(
        path for path in args.source.iterdir() if path.is_file()
    )
    small_files = [path for path in source_files if path.name != "rootfs.vhdx.zst"]
    main_bytes = sum(path.stat().st_size for path in small_files)

    for source in source_files:
        whole_checksum = sha256(source)
        parts = []
        if source.name != "rootfs.vhdx.zst" and source.stat().st_size <= args.chunk_size:
            copy_if_needed(source, args.output / source.name, whole_checksum)
            parts.append(
                {
                    "name": source.name,
                    "checksum": whole_checksum,
                    "size": source.stat().st_size,
                    "group": "main",
                }
            )
        else:
            is_vm = source.name == "rootfs.vhdx.zst"
            group_name = "main"
            group_bytes = 0
            group_index = 0
            with source.open("rb") as stream:
                index = 0
                while block := stream.read(args.chunk_size):
                    block_checksum = hashlib.sha256(block).hexdigest()
                    part_name = f"{source.name}.part{index:03d}"
                    part_path = args.output / part_name
                    write_part(part_path, block, block_checksum)

                    if is_vm:
                        if (
                            group_name == "main"
                            and main_bytes + len(block) <= args.max_release_bytes
                        ):
                            main_bytes += len(block)
                        else:
                            if group_name == "main":
                                group_index = 1
                                group_name = f"vm-{group_index:02d}"
                                group_bytes = 0
                            if group_bytes + len(block) > args.max_release_bytes:
                                group_index += 1
                                group_name = f"vm-{group_index:02d}"
                                group_bytes = 0
                            group_bytes += len(block)
                            groups[group_name] = {
                                "tag": f"{args.tag}-{group_name}"
                            }

                    parts.append(
                        {
                            "name": part_name,
                            "checksum": block_checksum,
                            "size": len(block),
                            "group": group_name,
                        }
                    )
                    index += 1

        manifest["files"][source.name] = {
            "checksum": whole_checksum,
            "size": source.stat().st_size,
            "parts": parts,
        }

    (args.output / MANIFEST_NAME).write_text(
        json.dumps(manifest, ensure_ascii=False, indent=2) + "\n",
        encoding="utf-8",
    )
    print(
        f"Prepared {len(manifest['files'])} files in {len(groups)} release groups: "
        + ", ".join(sorted(groups))
    )
    for name, item in manifest["files"].items():
        print(f"  {name}: {len(item['parts'])} parts")


if __name__ == "__main__":
    main()
