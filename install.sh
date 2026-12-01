#!/bin/bash
# Blitz Gateway installer for immutable, version-pinned GitHub releases.

set -euo pipefail

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Configuration
REPO_SLUG="holynakamoto/blitz-gateway"
REPO_URL="https://github.com/${REPO_SLUG}"
REPO_API="https://api.github.com/repos/${REPO_SLUG}"

log_info() {
    echo -e "${BLUE}[INFO]${NC} $1"
}

log_success() {
    echo -e "${GREEN}[SUCCESS]${NC} $1"
}

log_warning() {
    echo -e "${YELLOW}[WARNING]${NC} $1"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $1" >&2
}

usage() {
    echo "Usage: $0 vVERSION"
    echo "Example: $0 v0.6.0"
    echo ""
    echo "The requested GitHub release must be immutable and include a SHA-256"
    echo "digest for blitz-gateway_VERSION_amd64.deb."
}

if [ "$#" -ne 1 ]; then
    usage
    exit 1
fi

RELEASE_TAG="$1"
if [[ ! "$RELEASE_TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z][0-9A-Za-z.-]*)?$ ]]; then
    log_error "Invalid release version: $RELEASE_TAG"
    usage
    exit 1
fi

for REQUIRED_COMMAND in curl python3 sha256sum awk mktemp dpkg apt-get; do
    if ! command -v "$REQUIRED_COMMAND" >/dev/null 2>&1; then
        log_error "Required command not found: $REQUIRED_COMMAND"
        exit 1
    fi
done

if [ "$EUID" -ne 0 ] && ! command -v sudo >/dev/null 2>&1; then
    log_error "sudo is required when the installer is not run as root"
    exit 1
fi

# Detect OS
if [ ! -f /etc/os-release ]; then
    log_error "Cannot detect OS. This script supports Ubuntu 22.04/24.04 only."
    exit 1
fi

. /etc/os-release

if [ "$ID" != "ubuntu" ]; then
    log_error "This script supports Ubuntu only. Detected: $ID"
    exit 1
fi

OS_CODENAME="$VERSION_CODENAME"
log_info "Detected Ubuntu $OS_CODENAME"

VERSION_NUMBER="${RELEASE_TAG#v}"
ASSET_NAME="blitz-gateway_${VERSION_NUMBER}_amd64.deb"
RELEASE_API_URL="${REPO_API}/releases/tags/${RELEASE_TAG}"
CURL_FLAGS=(
    --proto '=https'
    --proto-redir '=https'
    --tlsv1.2
    --fail
    --silent
    --show-error
    --location
)

log_info "Fetching immutable release metadata for ${RELEASE_TAG}..."
if ! API_BODY=$(curl "${CURL_FLAGS[@]}" "$RELEASE_API_URL"); then
    log_error "Failed to fetch release metadata for ${RELEASE_TAG}"
    log_info "Release: ${REPO_URL}/releases/tag/${RELEASE_TAG}"
    exit 1
fi

# Parse the exact asset from structured metadata. The installer accepts only a
# published immutable release and GitHub's SHA-256 digest for that asset.
if ! RELEASE_DATA=$(
    printf '%s' "$API_BODY" | python3 -c '
import json
import re
import sys

expected_tag, asset_name, repo_url = sys.argv[1:]

try:
    release = json.load(sys.stdin)
except (json.JSONDecodeError, UnicodeDecodeError) as error:
    raise SystemExit(f"Invalid GitHub release metadata: {error}")

if release.get("tag_name") != expected_tag:
    raise SystemExit("Release metadata did not match the requested version")
if release.get("draft") is not False:
    raise SystemExit("The requested release is not published")
if release.get("immutable") is not True:
    raise SystemExit("The requested release is mutable; refusing installation")

assets = [asset for asset in release.get("assets", []) if asset.get("name") == asset_name]
if len(assets) != 1:
    raise SystemExit(f"Expected exactly one release asset named {asset_name}")

asset = assets[0]
if asset.get("state") != "uploaded":
    raise SystemExit("The release asset is not fully uploaded")

digest = asset.get("digest", "")
if re.fullmatch(r"sha256:[0-9a-fA-F]{64}", digest) is None:
    raise SystemExit("The release asset has no valid GitHub SHA-256 digest")

expected_url = f"{repo_url}/releases/download/{expected_tag}/{asset_name}"
if asset.get("browser_download_url") != expected_url:
    raise SystemExit("The release asset download URL did not match the expected repository")

print(digest.removeprefix("sha256:").lower(), expected_url, sep="\t")
' "$RELEASE_TAG" "$ASSET_NAME" "$REPO_URL"
); then
    log_error "Release metadata verification failed"
    exit 1
fi

IFS=$'\t' read -r EXPECTED_SHA256 DEB_URL <<< "$RELEASE_DATA"
if [[ ! "$EXPECTED_SHA256" =~ ^[0-9a-f]{64}$ ]] || [ -z "$DEB_URL" ]; then
    log_error "Release metadata parser returned invalid verification data"
    exit 1
fi

TEMP_DEB=$(mktemp --suffix=.deb)
cleanup() {
    rm -f -- "$TEMP_DEB"
}
trap cleanup EXIT

log_info "Downloading Blitz Gateway ${RELEASE_TAG}..."
if ! curl "${CURL_FLAGS[@]}" --output "$TEMP_DEB" "$DEB_URL"; then
    log_error "Failed to download ${ASSET_NAME}"
    exit 1
fi

ACTUAL_SHA256=$(sha256sum "$TEMP_DEB" | awk '{print $1}')
if [ "$ACTUAL_SHA256" != "$EXPECTED_SHA256" ]; then
    log_error "Package SHA-256 digest does not match immutable release metadata"
    log_error "Expected: $EXPECTED_SHA256"
    log_error "Received: $ACTUAL_SHA256"
    exit 1
fi
log_success "Verified package SHA-256: $EXPECTED_SHA256"

# The documented path keeps release parsing and verification unprivileged.
# Elevate only after the package is bound to the immutable release digest.
if [ "$EUID" -eq 0 ]; then
    ROOT_COMMAND=()
else
    ROOT_COMMAND=(sudo)
fi

log_info "Installing verified package..."
"${ROOT_COMMAND[@]}" dpkg -i "$TEMP_DEB" || {
    log_info "Installing dependencies..."
    "${ROOT_COMMAND[@]}" apt-get install -yf
    "${ROOT_COMMAND[@]}" dpkg -i "$TEMP_DEB"
}

log_success "Blitz Gateway installed successfully!"

# Show next steps
echo ""
log_info "Next steps:"
echo "  1. Edit configuration: sudo nano /etc/blitz-gateway/config.toml"
echo "  2. (Optional) Add TLS certificates"
echo "  3. Start service: sudo systemctl start blitz-gateway"
echo "  4. Check status: sudo systemctl status blitz-gateway"
echo "  5. View logs: sudo journalctl -u blitz-gateway -f"
echo ""
log_info "Documentation: ${REPO_URL}"
