import argparse
import json
import re
import zipfile
from pathlib import Path


def read_app_asar(path: Path) -> bytes:
    if zipfile.is_zipfile(path):
        with zipfile.ZipFile(path) as archive:
            matches = [
                name
                for name in archive.namelist()
                if name.lower().endswith("app/resources/app.asar")
            ]
            if not matches:
                raise RuntimeError("MSIX 中未找到 app/resources/app.asar")
            return archive.read(matches[0])
    return path.read_bytes()


def parse_code_manifest(text: str) -> dict:
    pattern = re.compile(
        r"JSON\.parse\('(\{\"version\":\"2\.\d+\.\d+\".*?"
        r"\"baseUrl\":\"https://downloads\.claude\.ai/claude-code-releases\".*?)\'\)",
        re.S,
    )
    candidates = []
    for match in pattern.finditer(text):
        try:
            item = json.loads(match.group(1))
        except json.JSONDecodeError:
            continue
        if item.get("baseUrl") == "https://downloads.claude.ai/claude-code-releases":
            candidates.append(item)

    if not candidates:
        raise RuntimeError("未找到 Claude Code 版本清单")

    def version_key(item: dict) -> tuple[int, ...]:
        return tuple(int(part) for part in item["version"].split("."))

    return max(candidates, key=version_key)


def parse_vm_manifest(text: str) -> dict:
    current = re.search(
        r'versions:\[\{sha:"([0-9a-f]{40})",publishedAt:"([^"]+)"',
        text,
    )
    if not current:
        raise RuntimeError("未找到 Cowork VM 版本清单")

    window = text[current.start() : current.start() + 20000]
    win32_start = window.find("win32:{")
    if win32_start < 0:
        raise RuntimeError("Cowork VM 清单中未找到 win32 平台")

    x64_start = window.find("x64:[", win32_start)
    if x64_start < 0:
        raise RuntimeError("Cowork VM 清单中未找到 win32-x64")

    platform_block = window[x64_start : x64_start + 12000]
    files = {}
    for name in ("rootfs.vhdx", "vmlinuz", "initrd"):
        pattern = re.compile(
            rf'\{{name:"{re.escape(name)}",checksum:"([0-9a-f]{{64}})","?'
            rf'size:(\d+).*?rawChecksum:"([0-9a-f]{{64}})","?rawSize:(\d+)',
            re.S,
        )
        match = pattern.search(platform_block)
        if not match:
            raise RuntimeError(f"Cowork VM 清单中未找到 {name}")
        files[name] = {
            "checksum": match.group(1),
            "size": int(match.group(2)),
            "raw_checksum": match.group(3),
            "raw_size": int(match.group(4)),
        }

    return {
        "sha": current.group(1),
        "published_at": current.group(2),
        "files": files,
    }


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--msix", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()

    text = read_app_asar(args.msix).decode("utf-8", errors="replace")
    app_version_match = re.search(r'appVersion":"([^"]+)"', text)
    if not app_version_match:
        raise RuntimeError("未找到 Claude Desktop 版本")

    code = parse_code_manifest(text)
    code_platforms = {}
    code_base = "https://downloads.claude.ai/claude-code-releases"
    for platform, filename in (
        ("win32-x64", "claude.exe.zst"),
        ("linux-x64", "claude.zst"),
    ):
        item = code["manifest"]["platforms"][platform]
        code_platforms[platform] = {
            "checksum": item["checksum"],
            "size": item["size"],
            "url": f"{code_base}/{code['version']}/{platform}/{filename}",
            "filename": filename,
        }

    vm = parse_vm_manifest(text)
    vm_url_base = f"https://downloads.claude.ai/vms/linux/x64/{vm['sha']}"
    for name, item in vm["files"].items():
        item["url"] = f"{vm_url_base}/{name}.zst"
        item["filename"] = f"{name}.zst"

    target = {
        "app_version": app_version_match.group(1),
        "code_version": code["version"],
        "code_platforms": code_platforms,
        "vm": vm,
    }
    args.output.write_text(
        json.dumps(target, ensure_ascii=False, indent=2) + "\n",
        encoding="utf-8",
    )
    print(json.dumps(target, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
