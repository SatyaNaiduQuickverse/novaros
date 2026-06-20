#!/bin/bash
# bootstrap.sh — one-line installer entry point for NovaROS on a fresh Pi 5.
#
#   curl -fsSL <raw-url>/bootstrap.sh | sudo bash                 # public repo
#   curl -fsSL <raw-url>/bootstrap.sh | sudo GH_TOKEN=ghp_xxx bash # private repo
#
# Clones the repo into the invoking user's home and runs scripts/provision.sh
# (which does host prep + per-Pi config + build + up). If a GH_TOKEN is given
# it is used ONLY for the clone and then scrubbed from the git remote, so the
# token is never written to .git/config on disk.
#
# Pass provisioner flags straight through, e.g.:
#   curl -fsSL .../bootstrap.sh | sudo bash -s -- --no-cellular --no-vision
#
# Must run as root (via sudo).

set -eu

REPO_OWNER="SatyaNaiduQuickverse"
REPO_NAME="Nova-robotics-drone-control-1"
BRANCH="main"
CLONE_DIR_NAME="novaros"

if [ "$(id -u)" -ne 0 ]; then echo "bootstrap: must run as root (pipe to 'sudo bash')"; exit 1; fi

# Resolve the real (non-root) user + home so the repo lands in the right place.
TARGET_USER="${SUDO_USER:-$(logname 2>/dev/null || echo root)}"
TARGET_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"; : "${TARGET_HOME:=/root}"
DEST="$TARGET_HOME/$CLONE_DIR_NAME"

echo "bootstrap: user=$TARGET_USER  dest=$DEST"

# Ensure git + curl present (minimal, before the big install.sh apt run).
if ! command -v git >/dev/null || ! command -v curl >/dev/null; then
    echo "bootstrap: installing git/curl ..."
    apt-get update -qq && apt-get install -y -qq git curl
fi

CLEAN_URL="https://github.com/$REPO_OWNER/$REPO_NAME.git"
if [ -n "${GH_TOKEN:-}" ]; then
    CLONE_URL="https://${GH_TOKEN}@github.com/$REPO_OWNER/$REPO_NAME.git"
else
    CLONE_URL="$CLEAN_URL"
fi

if [ -d "$DEST/.git" ]; then
    echo "bootstrap: repo exists at $DEST — updating"
    git -C "$DEST" remote set-url origin "$CLONE_URL"
    git -C "$DEST" fetch --depth 1 origin "$BRANCH"
    git -C "$DEST" checkout "$BRANCH"
    git -C "$DEST" reset --hard "origin/$BRANCH"
else
    echo "bootstrap: cloning $REPO_NAME ..."
    git clone --branch "$BRANCH" "$CLONE_URL" "$DEST"
fi

# Scrub any embedded token: reset the remote to the clean URL.
git -C "$DEST" remote set-url origin "$CLEAN_URL"
chown -R "$TARGET_USER":"$TARGET_USER" "$DEST" 2>/dev/null || true

echo "bootstrap: handing off to provisioner"
chmod +x "$DEST/scripts/"*.sh "$DEST/install.sh" 2>/dev/null || true
exec bash "$DEST/scripts/provision.sh" "$@"
