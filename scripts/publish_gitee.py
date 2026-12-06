import argparse
import json
import os
import time
from pathlib import Path

import requests


API = "https://gitee.com/api/v5"
MANIFEST_NAME = "gitee-manifest-v2.json"


def redact(text: str, token: str) -> str:
    if token:
        text = text.replace(token, "<redacted>")
    return text.replace("\r", " ").replace("\n", " ")[:1200]


def request_json(session, method, path, **kwargs):
    try:
        response = session.request(method, f"{API}{path}", timeout=60, **kwargs)
    except requests.RequestException as error:
        raise RuntimeError(f"{method} {path} failed: {type(error).__name__}") from None
    if response.status_code == 404:
        return None
    if response.status_code >= 400:
        raise RuntimeError(
            f"{method} {path} returned HTTP {response.status_code}: "
            f"{redact(response.text, getattr(session, 'redact_token', ''))}"
        )
    try:
        return response.json()
    except ValueError:
        raise RuntimeError(f"{method} {path} returned invalid JSON") from None


def upload_file(
    session,
    owner: str,
    repo_name: str,
    release_id: int,
    path: Path,
    retries: int = 5,
):
    url = f"{API}/repos/{owner}/{repo_name}/releases/{release_id}/attach_files"
    for attempt in range(1, retries + 1):
        try:
            with path.open("rb") as stream:
                response = session.post(
                    url,
                    files={"file": (path.name, stream)},
                    timeout=(30, 1800),
                )
        except requests.RequestException as error:
            if attempt == retries:
                raise RuntimeError(
                    f"Upload {path.name} failed after {retries} attempts: "
                    f"{type(error).__name__}"
                ) from None
            delay = 10 * attempt
            print(
                f"Upload {path.name} failed ({type(error).__name__}); "
                f"retrying in {delay}s"
            )
            time.sleep(delay)
            continue

        if response.status_code in (429, 500, 502, 503, 504):
            if attempt == retries:
                raise RuntimeError(
                    f"Upload {path.name} returned HTTP {response.status_code} "
                    f"after {retries} attempts"
                )
            delay = 10 * attempt
            print(
                f"Upload {path.name} returned HTTP {response.status_code}; "
                f"retrying in {delay}s"
            )
            time.sleep(delay)
            continue
        if response.status_code >= 400:
            raise RuntimeError(
                f"Upload {path.name} returned HTTP {response.status_code}: "
                f"{redact(response.text, getattr(session, 'redact_token', ''))}"
            )
        return response.json()

    raise RuntimeError(f"Upload {path.name} failed")


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--tag", required=True)
    parser.add_argument("--assets", required=True, type=Path)
    parser.add_argument("--manifest", type=Path)
    parser.add_argument(
        "--owner",
        default=os.environ.get("GITEE_OWNER", "yuexuecheng"),
    )
    parser.add_argument("--repo-name", default="claude-desktop-mirror")
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--metadata-only", action="store_true")
    args = parser.parse_args()

    token = os.environ.get("GITEE_TOKEN", "").strip()
    if not token:
        raise RuntimeError("GITEE_TOKEN is not configured")

    session = requests.Session()
    session.headers.update({"Authorization": f"token {token}"})
    session.redact_token = token

    repo = request_json(
        session,
        "GET",
        f"/repos/{args.owner}/{args.repo_name}",
    )
    if not repo:
        raise RuntimeError(
            f"Unable to read Gitee repository {args.owner}/{args.repo_name}"
        )
    if repo.get("private"):
        request_json(
            session,
            "PATCH",
            f"/repos/{args.owner}/{args.repo_name}",
            data={
                "name": args.repo_name,
                "description": "Verified Claude Desktop Code and Cowork component mirror",
                "public": "1",
                "private": "false",
            },
        )

    manifest_path = args.manifest or (args.assets / MANIFEST_NAME)
    manifest = None
    if manifest_path.exists():
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    groups = manifest.get("groups", {}) if manifest else {"main": {"tag": args.tag}}
    if "main" not in groups:
        groups["main"] = {"tag": args.tag}

    branch = repo.get("default_branch", "master")
    release_by_group = {}
    for group, group_info in groups.items():
        if args.metadata_only and group != "main":
            continue
        release_tag = group_info.get("tag", args.tag)
        release = request_json(
            session,
            "GET",
            f"/repos/{args.owner}/{args.repo_name}/releases/tags/{release_tag}",
        )
        if not release:
            if args.dry_run:
                print(f"Would create Gitee release {release_tag}")
                release_by_group[group] = None
                continue
            release = request_json(
                session,
                "POST",
                f"/repos/{args.owner}/{args.repo_name}/releases",
                data={
                    "tag_name": release_tag,
                    "name": release_tag,
                    "body": (
                        "Anthropic official components verified by SHA256. "
                        "Large files are split into verified parts; "
                        f"download {MANIFEST_NAME} for file and part checksums."
                    ),
                    "target_commitish": branch,
                    "prerelease": "false",
                },
            )
        if not release:
            raise RuntimeError(f"Unable to create or read Gitee release {release_tag}")
        release_by_group[group] = release

    required_by_group = {group: [] for group in groups}
    if manifest:
        for file_info in manifest.get("files", {}).values():
            for part in file_info.get("parts", []):
                if args.metadata_only and part.get("size", 0) > 1024 * 1024:
                    continue
                group = part.get("group", "main")
                required_by_group.setdefault(group, []).append(part["name"])

    for group in groups:
        if group not in release_by_group:
            continue
        if release_by_group[group] is None:
            continue
        release_id = release_by_group[group]["id"]
        existing = request_json(
            session,
            "GET",
            f"/repos/{args.owner}/{args.repo_name}/releases/{release_id}/attach_files",
            params={"per_page": 100},
        ) or []
        existing_names = {item["name"] for item in existing}

        names = required_by_group.get(group, [])
        if group == "main" and manifest_path.exists():
            names = [*names, MANIFEST_NAME]
        for name in dict.fromkeys(names):
            if name in existing_names:
                continue
            path = args.assets / name
            if not path.is_file():
                raise RuntimeError(f"Missing local Gitee asset: {path}")
            if args.dry_run:
                print(f"Would upload {group}/{name}")
                continue
            print(f"Uploading {group}/{name} ({path.stat().st_size} bytes)")
            upload_file(session, args.owner, args.repo_name, release_id, path)

        if (
            group != "main"
            and manifest_path.exists()
            and MANIFEST_NAME not in existing_names
        ):
            if args.dry_run:
                print(f"Would upload {group}/{MANIFEST_NAME}")
                continue
            print(f"Uploading {group}/{MANIFEST_NAME}")
            upload_file(
                session,
                args.owner,
                args.repo_name,
                release_id,
                manifest_path,
            )

    print(f"Gitee mirror ready: https://gitee.com/{args.owner}/{args.repo_name}")


if __name__ == "__main__":
    main()
