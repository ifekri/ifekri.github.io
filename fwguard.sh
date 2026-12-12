#!/usr/bin/env sh
set -eu

# FWGuard verified bootstrap installer.
# Downloads only official SHA256SUMS-verified GitHub Release artifacts and
# delegates all host installation, systemd setup, and recovery logic to the
# compiled Rust `fwguard` binary (never applies firewall rules in shell).

REPO="ifekri/fwGuard"
VERSION="${FWGUARD_VERSION:-latest}"
MODE="tarball"
OPT_PLAN=0
OPT_NO_START=0
OPT_AUTO_UPDATE=""
OPT_JSON=0
ROOT_DIR=""
TMP_DIR=""

say() { printf '%s\n' "$*"; }
warn() { printf 'fwguard-install warning: %s\n' "$*" >&2; }
fail() { printf 'fwguard-install error: %s\n' "$*" >&2; exit 1; }

cleanup() {
  if [ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ]; then
    rm -rf "$TMP_DIR"
  fi
}
trap cleanup EXIT HUP INT TERM

usage() {
  cat <<'USAGE'
FWGuard Verified Bootstrap Installer

Usage:
  curl -fsSL https://ifekri.github.io/fwguard.sh | sh
  curl -fsSL https://ifekri.github.io/fwguard.sh | sh -s -- [options]

Options:
  --version TAG     Install a specific release tag (e.g. v0.1.1). Default: latest.
  --deb             Install the signed/checksummed Debian/Ubuntu .deb via apt-get.
  --plan            Preview Rust installer actions without modifying the host.
  --no-start        Stage binaries and systemd units without starting services.
  --auto-update     Enable automatic background updates (default on fresh install).
  --no-auto-update  Disable automatic background updates during installation.
  --root DIR        Stage installation under DIR instead of / (tarball mode only).
  --json            Emit structured JSON output from `fwguard install`.
  -h, --help        Show this help text.
USAGE
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --version)
      [ "$#" -ge 2 ] || fail "--version requires a release tag argument (e.g. v0.1.1)."
      VERSION="$2"
      shift 2
      ;;
    --deb)
      MODE="deb"
      shift
      ;;
    --plan)
      OPT_PLAN=1
      shift
      ;;
    --no-start)
      OPT_NO_START=1
      shift
      ;;
    --auto-update)
      [ "$OPT_AUTO_UPDATE" != "disable" ] || fail "cannot combine --auto-update and --no-auto-update."
      OPT_AUTO_UPDATE="enable"
      shift
      ;;
    --no-auto-update)
      [ "$OPT_AUTO_UPDATE" != "enable" ] || fail "cannot combine --auto-update and --no-auto-update."
      OPT_AUTO_UPDATE="disable"
      shift
      ;;
    --root)
      [ "$#" -ge 2 ] || fail "--root requires a target directory path."
      ROOT_DIR="$2"
      shift 2
      ;;
    --json)
      OPT_JSON=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      fail "unknown option: $1 (pass --help for usage)."
      ;;
  esac
done

if [ "$MODE" = "deb" ]; then
  [ "$OPT_PLAN" -eq 0 ] || fail "--plan is supported in tarball ('fwguard install') mode, not --deb."
  [ "$OPT_NO_START" -eq 0 ] || fail "--no-start is supported in tarball ('fwguard install') mode, not --deb."
  [ -z "$ROOT_DIR" ] || fail "--root is supported in tarball ('fwguard install') mode, not --deb."
  [ "$OPT_JSON" -eq 0 ] || fail "--json is supported in tarball ('fwguard install') mode, not --deb."
fi

case "$VERSION" in
  latest) ;;
  v*) ;;
  *) VERSION="v${VERSION}" ;;
esac

if [ "$VERSION" != "latest" ]; then
  printf '%s' "$VERSION" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z]+)*$' \
    || fail "invalid release version format: $VERSION"
fi

OS_NAME="$(uname -s 2>/dev/null || printf unknown)"
[ "$OS_NAME" = "Linux" ] || fail "FWGuard supports Linux hosts only (detected: $OS_NAME)."

RAW_ARCH="$(uname -m 2>/dev/null || printf unknown)"
case "$RAW_ARCH" in
  x86_64|amd64)
    TAR_ARCH="x86_64"
    DEB_ARCH="amd64"
    ;;
  aarch64|arm64)
    TAR_ARCH="aarch64"
    DEB_ARCH="arm64"
    ;;
  *)
    fail "unsupported CPU architecture: $RAW_ARCH (supported: x86_64, aarch64)."
    ;;
esac

command -v awk >/dev/null 2>&1 || fail "awk is required for SHA256SUMS verification."

if command -v curl >/dev/null 2>&1; then
  DOWNLOADER="curl"
elif command -v wget >/dev/null 2>&1; then
  DOWNLOADER="wget"
else
  fail "curl or wget is required."
fi

if command -v sha256sum >/dev/null 2>&1; then
  HASHER="sha256sum"
elif command -v shasum >/dev/null 2>&1; then
  HASHER="shasum"
else
  fail "sha256sum (or shasum) is required for cryptographic digest verification."
fi

if [ "$MODE" = "tarball" ]; then
  command -v tar >/dev/null 2>&1 || fail "tar is required."
else
  command -v apt-get >/dev/null 2>&1 || fail "--deb requires apt-get (Debian/Ubuntu)."
fi

download_file() {
  url="$1"
  dest="$2"
  if [ "$DOWNLOADER" = "curl" ]; then
    if curl --proto '=https' --tlsv1.2 --version >/dev/null 2>&1; then
      curl --proto '=https' --tlsv1.2 -fsSL --retry 3 --retry-delay 1 "$url" -o "$dest" \
        || fail "failed to download $url"
    else
      curl -fsSL --retry 3 --retry-delay 1 "$url" -o "$dest" \
        || fail "failed to download $url"
    fi
  else
    wget -qO "$dest" "$url" || fail "failed to download $url"
  fi
  [ -s "$dest" ] || fail "downloaded file is empty: $url"
}

compute_sha256() {
  file="$1"
  if [ "$HASHER" = "sha256sum" ]; then
    sha256sum "$file" | awk '{ print tolower($1) }'
  else
    shasum -a 256 "$file" | awk '{ print tolower($1) }'
  fi
}

lookup_sha256() {
  sums_file="$1"
  target="$2"
  awk -v target="$target" '
    function norm(n) { sub(/^\*/, "", n); return n }
    { sub(/\r$/, "", $0) }
    /^[0-9a-fA-F]{64}[ \t]+/ {
      if (NF == 2 && norm($2) == target) {
        count++
        digest = tolower($1)
      }
    }
    END {
      if (count == 1) {
        print digest
      } else {
        exit 1
      }
    }
  ' "$sums_file"
}

find_deb_filename() {
  sums_file="$1"
  deb_arch="$2"
  awk -v deb_arch="$deb_arch" '
    function norm(n) { sub(/^\*/, "", n); return n }
    { sub(/\r$/, "", $0) }
    /^[0-9a-fA-F]{64}[ \t]+/ {
      name = norm($2)
      if (NF == 2 && name ~ ("^fwguard_[^/[:space:]]+_" deb_arch "\\.deb$")) {
        count++
        found = name
      }
    }
    END {
      if (count == 1) {
        print found
      } else {
        exit 1
      }
    }
  ' "$sums_file"
}

verify_artifact() {
  sums_file="$1"
  file_path="$2"
  asset_name="$3"
  expected="$(lookup_sha256 "$sums_file" "$asset_name")" \
    || fail "artifact $asset_name missing or duplicated in SHA256SUMS."
  actual="$(compute_sha256 "$file_path")"
  [ "$actual" = "$expected" ] \
    || fail "SHA-256 verification failed for $asset_name (expected $expected, got $actual)."
  say "Verified SHA-256 ($asset_name): $actual"
}

run_privileged() {
  if [ "$(id -u)" -eq 0 ]; then
    "$@"
  elif command -v sudo >/dev/null 2>&1; then
    if sudo -n true 2>/dev/null || [ -t 0 ]; then
      sudo "$@"
    elif [ -e /dev/tty ]; then
      sudo "$@" </dev/tty
    else
      fail "root privileges are required and no interactive terminal is available; rerun with sudo."
    fi
  else
    fail "root privileges (or sudo) are required to install FWGuard."
  fi
}

TMP_DIR="$(umask 077 && mktemp -d 2>/dev/null || mktemp -d -t fwguard-install)"
[ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ] || fail "failed to create temporary directory."

if [ "$VERSION" = "latest" ]; then
  BASE_URL="https://github.com/${REPO}/releases/latest/download"
else
  BASE_URL="https://github.com/${REPO}/releases/download/${VERSION}"
fi

SUMS_FILE="$TMP_DIR/SHA256SUMS"
say "Fetching release checksum manifest ($VERSION)..."
download_file "${BASE_URL}/SHA256SUMS" "$SUMS_FILE"

if [ "$MODE" = "deb" ]; then
  DEB_FILE="$(find_deb_filename "$SUMS_FILE" "$DEB_ARCH")" \
    || fail "could not locate a unique fwguard_*_${DEB_ARCH}.deb entry in SHA256SUMS."
  DEB_PATH="$TMP_DIR/$DEB_FILE"
  say "Downloading $DEB_FILE..."
  download_file "${BASE_URL}/${DEB_FILE}" "$DEB_PATH"
  verify_artifact "$SUMS_FILE" "$DEB_PATH" "$DEB_FILE"

  say "Installing $DEB_FILE via apt-get (initializes in observe mode)..."
  run_privileged apt-get install -y "$DEB_PATH"

  if [ "$OPT_AUTO_UPDATE" = "enable" ]; then
    run_privileged fwguard update enable
  elif [ "$OPT_AUTO_UPDATE" = "disable" ]; then
    run_privileged fwguard update disable
  fi
  exit 0
fi

ARCHIVE_NAME="fwguard-linux-${TAR_ARCH}.tar.gz"
ARCHIVE_PATH="$TMP_DIR/$ARCHIVE_NAME"
EXTRACT_DIR="$TMP_DIR/extract"

say "Downloading $ARCHIVE_NAME..."
download_file "${BASE_URL}/${ARCHIVE_NAME}" "$ARCHIVE_PATH"
verify_artifact "$SUMS_FILE" "$ARCHIVE_PATH" "$ARCHIVE_NAME"

mkdir -p "$EXTRACT_DIR"
tar -xzf "$ARCHIVE_PATH" -C "$EXTRACT_DIR"

STAGE_DIR="$EXTRACT_DIR/fwguard-linux-${TAR_ARCH}"
FWGUARD_BIN="$STAGE_DIR/fwguard"
[ -d "$STAGE_DIR" ] && [ ! -L "$STAGE_DIR" ] || fail "unexpected archive layout (missing fwguard-linux-${TAR_ARCH})."
[ -f "$FWGUARD_BIN" ] && [ ! -L "$FWGUARD_BIN" ] && [ -x "$FWGUARD_BIN" ] \
  || fail "extracted fwguard binary is missing or not executable."

set -- install --from-dir "$STAGE_DIR"
[ "$OPT_PLAN" -eq 0 ] || set -- "$@" --plan
[ "$OPT_NO_START" -eq 0 ] || set -- "$@" --no-start
if [ "$OPT_AUTO_UPDATE" = "enable" ]; then
  set -- "$@" --auto-update
elif [ "$OPT_AUTO_UPDATE" = "disable" ]; then
  set -- "$@" --no-auto-update
fi
if [ -n "$ROOT_DIR" ]; then
  set -- "$@" --root "$ROOT_DIR"
fi
[ "$OPT_JSON" -eq 0 ] || set -- "$@" --json

if [ "$OPT_PLAN" -eq 1 ] || [ -n "$ROOT_DIR" ]; then
  "$FWGUARD_BIN" "$@"
else
  run_privileged "$FWGUARD_BIN" "$@"
fi
