#!/usr/bin/env python3
"""Mirror upstream repositories into the current GitHub account.

Reads per-group config files under mirror/<group>/repos.txt and mirrors each
repository to github.com/<owner>/mirror-<group>-<repo>.

Usage:
    python3 mirror/sync.py [--group GROUP]

Environment:
    MIRROR_TOKEN: GitHub personal access token with 'public_repo' scope (or
                  'repo' scope for private mirrors).
"""

import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path

# Map group directory name -> upstream base URL.
GROUP_BASE_URLS = {
    "nebrassy": "https://github.com/nebrassy",
    "lineageos": "https://github.com/LineageOS",
    "teamwin": "https://github.com/TeamWin",
    "orangefox": "https://gitlab.com/OrangeFox",
    "github": "https://github.com",
}

REPO_ROOT = Path(__file__).resolve().parent


def github_api_request(url, token, method="GET", data=None):
    headers = {
        "Accept": "application/vnd.github+json",
        "Authorization": f"token {token}",
        "X-GitHub-Api-Version": "2022-11-28",
        "User-Agent": "OrangeFox-rodin-mirror-sync",
    }
    body = None
    if data is not None:
        body = json.dumps(data).encode("utf-8")
        headers["Content-Type"] = "application/json"

    req = urllib.request.Request(url, data=body, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=60) as resp:
            return resp.status, resp.read().decode("utf-8", errors="replace")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", errors="replace")


def repo_exists(owner, repo, token):
    status, _ = github_api_request(
        f"https://api.github.com/repos/{owner}/{repo}", token
    )
    return status == 200


def create_repo(owner, repo, token, description):
    if repo_exists(owner, repo, token):
        print(f"  target repo {owner}/{repo} already exists")
        return True

    # Try personal account endpoint first.
    status, body = github_api_request(
        "https://api.github.com/user/repos",
        token,
        method="POST",
        data={
            "name": repo,
            "description": description,
            "private": False,
            "has_issues": False,
            "has_wiki": False,
            "has_projects": False,
        },
    )

    if status == 201:
        print(f"  created target repo {owner}/{repo}")
        return True

    # If that failed because the token belongs to an org member rather than
    # the user directly, fall back to the org endpoint.
    if status in (403, 404):
        status2, body2 = github_api_request(
            f"https://api.github.com/orgs/{owner}/repos",
            token,
            method="POST",
            data={
                "name": repo,
                "description": description,
                "private": False,
                "has_issues": False,
                "has_wiki": False,
                "has_projects": False,
            },
        )
        if status2 == 201:
            print(f"  created target repo {owner}/{repo} under org")
            return True
        print(
            f"  failed to create {owner}/{repo} (personal status {status}, "
            f"org status {status2}): {body2}",
            file=sys.stderr,
        )
    else:
        print(
            f"  failed to create {owner}/{repo} (status {status}): {body}",
            file=sys.stderr,
        )

    return False


def run_git(args, cwd=None, check=True, retries=1):
    for attempt in range(retries + 1):
        try:
            result = subprocess.run(
                ["git", *args],
                cwd=cwd,
                check=check,
                capture_output=True,
                text=True,
            )
            return result
        except subprocess.CalledProcessError as e:
            print(f"  git error (attempt {attempt + 1}): {e.stderr.strip()}", file=sys.stderr)
            if attempt < retries:
                wait = 10 * (attempt + 1)
                print(f"  retrying in {wait}s...")
                time.sleep(wait)
            else:
                raise


def mirror_repo(group, repo, owner, token):
    base_url = GROUP_BASE_URLS[group]
    source_url = f"{base_url}/{repo}.git"
    safe_name = repo.replace("/", "-")
    target_repo = f"mirror-{group}-{safe_name}"
    target_url = (
        f"https://x-access-token:{token}@github.com/{owner}/{target_repo}.git"
    )

    print(f"[{group}] {repo} -> {owner}/{target_repo}")

    description = f"Mirror of {source_url}"
    if not create_repo(owner, target_repo, token, description):
        return False

    workdir = tempfile.mkdtemp(prefix=f"mirror-{group}-{safe_name}-")
    try:
        print(f"  cloning {source_url}")
        run_git(["clone", "--mirror", source_url, str(workdir)], retries=2)

        print(f"  pushing mirror to {owner}/{target_repo}")
        run_git(["push", "--mirror", target_url], cwd=workdir, retries=2)

        print(f"  OK")
        return True
    finally:
        shutil.rmtree(workdir, ignore_errors=True)


def load_group(group):
    config_file = REPO_ROOT / group / "repos.txt"
    if not config_file.exists():
        print(f"config not found: {config_file}", file=sys.stderr)
        return []
    repos = []
    for line in config_file.read_text().splitlines():
        line = line.strip()
        if line and not line.startswith("#"):
            repos.append(line)
    return repos


def main():
    parser = argparse.ArgumentParser(description="Mirror upstream repos to GitHub")
    parser.add_argument(
        "--group",
        choices=list(GROUP_BASE_URLS.keys()) + ["all"],
        default="all",
        help="Which group to mirror (default: all)",
    )
    args = parser.parse_args()

    token = os.environ.get("MIRROR_TOKEN")
    if not token:
        print("MIRROR_TOKEN environment variable is required", file=sys.stderr)
        sys.exit(1)

    owner = os.environ.get("GITHUB_REPOSITORY_OWNER")
    if not owner:
        print("GITHUB_REPOSITORY_OWNER environment variable is required", file=sys.stderr)
        sys.exit(1)

    groups = list(GROUP_BASE_URLS.keys()) if args.group == "all" else [args.group]

    failed = []
    for group in groups:
        repos = load_group(group)
        if not repos:
            continue
        print(f"\n=== Mirroring group: {group} ({len(repos)} repos) ===")
        for repo in repos:
            try:
                if not mirror_repo(group, repo, owner, token):
                    failed.append((group, repo))
            except Exception as e:
                print(f"  FAILED: {e}", file=sys.stderr)
                failed.append((group, repo))

    print("\n=== Summary ===")
    if failed:
        print(f"Failed repos ({len(failed)}):")
        for group, repo in failed:
            print(f"  {group}/{repo}")
        sys.exit(1)
    print("All repos mirrored successfully.")


if __name__ == "__main__":
    main()
