import argparse
import os
import time
from pathlib import Path

import requests


API = "https://gitee.com/api/v5"


def request_json(session, method, path, **kwargs):
    response = session.request(method, f"{API}{path}", timeout=60, **kwargs)
    if response.status_code == 404:
        return None
    response.raise_for_status()
    return response.json()


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--tag", required=True)
    parser.add_argument("--assets", required=True, type=Path)
    parser.add_argument("--repo-name", default="claude-desktop-mirror")
    args = parser.parse_args()

    token = os.environ.get("GITEE_TOKEN", "").strip()
    if not token:
        raise RuntimeError("GITEE_TOKEN is not configured")

    session = requests.Session()
    params = {"access_token": token}
    user = request_json(session, "GET", "/user", params=params)
    if not user:
        raise RuntimeError("Unable to read Gitee user")
    owner = user["login"]

    repo = request_json(
        session,
        "GET",
        f"/repos/{owner}/{args.repo_name}",
        params=params,
    )
    if not repo:
        request_json(
            session,
            "POST",
            "/user/repos",
            params=params,
            data={
                "name": args.repo_name,
                "description": "Verified Claude Desktop Code and Cowork component mirror",
                "auto_init": "true",
                "private": "false",
                "has_issues": "false",
                "has_wiki": "false",
            },
        )
        time.sleep(3)
        repo = request_json(
            session,
            "GET",
            f"/repos/{owner}/{args.repo_name}",
            params=params,
        )
    if not repo:
        raise RuntimeError("Unable to create or read Gitee repository")

    branch = repo.get("default_branch", "master")
    release = request_json(
        session,
        "GET",
        f"/repos/{owner}/{args.repo_name}/releases/tags/{args.tag}",
        params=params,
    )
    if not release:
        release = request_json(
            session,
            "POST",
            f"/repos/{owner}/{args.repo_name}/releases",
            params=params,
            data={
                "tag_name": args.tag,
                "name": args.tag,
                "body": (
                    "Anthropic official components verified by SHA256. "
                    "Large files are stored as 64 MiB parts; "
                    "gitee-manifest.json contains part and whole-file checksums."
                ),
                "target_commitish": branch,
                "prerelease": "false",
            },
        )
    if not release:
        raise RuntimeError("Unable to create Gitee release")

    release_id = release["id"]
    existing = request_json(
        session,
        "GET",
        f"/repos/{owner}/{args.repo_name}/releases/{release_id}/attach_files",
        params={**params, "per_page": 100},
    ) or []
    existing_names = {item["name"] for item in existing}

    for path in sorted(args.assets.iterdir()):
        if not path.is_file() or path.name in existing_names:
            continue
        print(f"Uploading {path.name} ({path.stat().st_size} bytes)")
        for attempt in range(1, 4):
            try:
                with path.open("rb") as stream:
                    response = session.post(
                        (
                            f"{API}/repos/{owner}/{args.repo_name}/releases/"
                            f"{release_id}/attach_files"
                        ),
                        params=params,
                        files={"file": (path.name, stream)},
                        timeout=(30, 300),
                    )
                response.raise_for_status()
                break
            except Exception:
                if attempt == 3:
                    raise
                time.sleep(5 * attempt)

    print(f"Gitee mirror ready: https://gitee.com/{owner}/{args.repo_name}")


if __name__ == "__main__":
    main()
