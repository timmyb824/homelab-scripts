#!/usr/bin/env bash
#
# refresh-redis-key.sh
#
# Refresh the redis APT signing key and source list on Debian/Ubuntu
# without using apt-key (compatible with Debian 12 / Ubuntu 22.04+).

set -euo pipefail

KEYRING_DIR="/usr/share/keyrings"
KEYRING="$KEYRING_DIR/redis-archive-keyring.gpg"
SOURCES_LIST="/etc/apt/sources.list.d/redis.list"
REPO_LINE="deb [signed-by=/usr/share/keyrings/redis-archive-keyring.gpg] https://packages.redis.io/deb bookworm main"

echo "==> Refreshing Redis APT key and repo"

# Create keyring directory if missing
sudo install -d -m 0755 "$KEYRING_DIR"

# Remove any legacy key files (optional safe cleanup)
sudo rm -f /etc/apt/trusted.gpg.d/redis*.gpg || true

# Download and (re)install the current key (overwrite if needed)
echo "==> Downloading Redis GPG key..."
curl -fsSL https://packages.redis.io/keys/deb | sudo gpg --dearmor --yes -o "$KEYRING"

# Ensure correct permissions
sudo chmod 0644 "$KEYRING"

# Write/refresh the apt source list
echo "==> Writing source list entry..."
echo "$REPO_LINE" | sudo tee "$SOURCES_LIST" > /dev/null

# Update package metadata
echo "==> Running apt update..."
sudo apt update

echo "==> Redis APT key and repo refreshed successfully."
