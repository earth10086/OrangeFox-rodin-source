# Upstream mirror workflow

This directory holds the GitHub Actions workflow and config files that mirror
the upstream repositories used by `OrangeFox-rodin-source` into the current
GitHub account. Mirrors live at:

```
https://github.com/<your-username>/mirror-<group>-<repo-name>
```

For example, `https://github.com/nebrassy/android_build` becomes
`https://github.com/earth10086/mirror-nebrassy-android_build`.

## Why mirror?

GitHub Actions free runners have much better connectivity to GitHub than to
GitLab or `android.googlesource.com`. By mirroring the non-AOSP upstreams once
per week, the main build workflow can sync from GitHub-hosted mirrors instead
of pulling directly from slow/remote sources every run.

AOSP platform repositories are **not** mirrored here; use a domestic mirror
(such as Tsinghua TUNA or USTC) for those via the custom manifest.

## Directory layout

```
mirror/
├── sync.py                 # Python script that does the actual mirroring
├── README.md               # This file
├── nebrassy/repos.txt      # Repos under https://github.com/nebrassy
├── lineageos/repos.txt     # Repos under https://github.com/LineageOS
├── teamwin/repos.txt       # Repos under https://github.com/TeamWin
├── orangefox/repos.txt     # Repos under https://gitlab.com/OrangeFox
└── github/repos.txt        # Other generic GitHub repos used by the manifest
```

## Required secret

The workflow needs a GitHub personal access token with permission to create
public repositories and push to them.

1. Go to **Settings -> Developer settings -> Personal access tokens -> Tokens
   (classic)**.
2. Generate a new token with the **`public_repo`** scope (use **`repo`** if you
   want private mirrors).
3. In this repository, go to **Settings -> Secrets and variables -> Actions**.
4. Create a new repository secret named **`MIRROR_TOKEN`** and paste the token.

## Running the workflow

- It runs automatically every Sunday at 02:00 UTC.
- You can also trigger it manually from the **Actions** tab, optionally choosing
  a single group to mirror.

## Adding a new upstream repo

1. Edit the appropriate `mirror/<group>/repos.txt` file.
2. Commit and push.
3. Run the workflow manually or wait for the next scheduled run.
