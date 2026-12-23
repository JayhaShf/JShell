#!/usr/bin/env bash
# Install JShell on Linux from the latest GitHub Release, a local release
# archive, or the current source checkout.
set -euo pipefail

REPO="JayhaShf/JShell"
RAW_BASE="https://raw.githubusercontent.com/${REPO}"
RELEASE_BASE="${JSHELL_RELEASE_BASE_URL:-https://github.com/${REPO}/releases/download}"
RELEASE_BASE="${RELEASE_BASE%/}"

SCRIPT_PATH="$(realpath -- "${BASH_SOURCE[0]}")"
SCRIPT_DIR="$(dirname -- "$SCRIPT_PATH")"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"

VERSION_SPEC="latest"
VERSION_SET=0
MODE="release"
ARCHIVE=""
CHECKSUM=""
PREFIX_ARG=""
SCOPE="user"
SCOPE_SET=0
INSTALL_DEPS=0
SKIP_DEPS_CHECK=0
DRY_RUN=0
NEED_ROOT=0
TMP_DIR=""
TAG=""
ASSET_TAG=""
BINARY=""
LICENSE_FILE=""
OFL_FILE=""
NOTICE_FILE=""
DESKTOP_SRC=""
ICON_SRC=""
PREFIX=""
BIN_DIR=""
DATA_DIR=""
RELEASE_URL=""

die() {
    echo "error: $*" >&2
    exit 1
}

info() {
    echo "==> $*"
}

warn() {
    echo "warning: $*" >&2
}

usage() {
    cat <<'EOF'
Usage: scripts/install-linux.sh [OPTIONS]

Install JShell on Linux from the latest GitHub Release, a local release
archive, or a local source checkout.

Source options:
  --version <TAG|latest>   Release tag to install, e.g. v1.0.2 (default: latest)
  --archive <FILE>         Install from a local release tarball
  --checksum <FILE>        SHA256SUMS file for --archive
                           (defaults to a sibling SHA256SUMS when present)
  --build                  Build this checkout with `cargo build --locked --release`

Install location options:
  --user                   Install under ~/.local (default, no root required)
  --system                 Install under /usr/local (uses sudo when needed)
  --prefix <DIR>           Explicit absolute install prefix
                           (default: ~/.local for --user, /usr/local for --system)

Other options:
  --install-deps           Install missing runtime packages with the system
                           package manager (pacman, apt, dnf, or zypper)
  --skip-deps-check        Skip the runtime shared-library check
  --dry-run                Print the install plan without changing anything
  -h, --help               Show this help

Environment:
  JSHELL_RELEASE_BASE_URL  Override the release download base URL, e.g. a mirror
EOF
}

cleanup() {
    if [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]]; then
        rm -rf -- "$TMP_DIR"
    fi
}
trap cleanup EXIT

require_cmd() {
    local command_name="$1"
    command -v "$command_name" >/dev/null 2>&1 || die "required command not found: $command_name"
}

cargo_target_directory() {
    local metadata target_dir
    if metadata="$(cd -- "$REPO_ROOT" && cargo metadata --locked --format-version 1 --no-deps 2>/dev/null)"; then
        target_dir="$(
            printf '%s' "$metadata" \
                | grep -o '"target_directory":"[^"]*"' \
                | head -n 1 \
                | cut -d'"' -f4
        )"
        if [[ -n "$target_dir" ]]; then
            printf '%s\n' "$target_dir"
            return 0
        fi
    fi
    printf '%s\n' "$REPO_ROOT/target"
}

run_as_root() {
    if (( EUID == 0 )); then
        "$@"
    elif command -v sudo >/dev/null 2>&1; then
        sudo -- "$@"
    else
        die "root privileges are required (install sudo or run as root)"
    fi
}

is_prefix_writable() {
    local dir="$PREFIX"
    while [[ ! -e "$dir" ]]; do
        dir="$(dirname -- "$dir")"
    done
    [[ -d "$dir" && -w "$dir" ]]
}

check_linux() {
    [[ "$(uname -s)" == "Linux" ]] || die "this installer only supports Linux"
}

check_release_arch() {
    local machine
    machine="$(uname -m)"
    if [[ "$machine" != "x86_64" ]]; then
        die "prebuilt Linux releases are only published for x86_64 (detected: $machine); use --build from a source checkout"
    fi
}

check_glibc_baseline() {
    local ldd_version glibc_version major minor
    ldd_version="$(ldd --version 2>&1 || true)"
    if [[ "$ldd_version" == *[Mm]usl* ]]; then
        die "prebuilt Linux releases require glibc, but a musl libc system was detected; use --build"
    fi

    glibc_version="$(getconf GNU_LIBC_VERSION 2>/dev/null | awk '{print $2}' || true)"
    if [[ -z "$glibc_version" ]]; then
        glibc_version="$(printf '%s\n' "$ldd_version" | head -n 1 | awk '{print $NF}')"
    fi

    if [[ "$glibc_version" =~ ^([0-9]+)\.([0-9]+) ]]; then
        major="${BASH_REMATCH[1]}"
        minor="${BASH_REMATCH[2]}"
        if (( major < 2 || (major == 2 && minor < 35) )); then
            die "prebuilt Linux releases require glibc 2.35 or newer (detected: $glibc_version); use --build"
        fi
    else
        warn "could not determine the glibc version; continuing with runtime library check"
    fi
}

resolve_latest_tag() {
    local effective_url
    effective_url="$(curl -fsSIL --retry 3 --retry-delay 2 --connect-timeout 15 \
        -o /dev/null -w '%{url_effective}' \
        "https://github.com/${REPO}/releases/latest")" \
        || die "failed to resolve the latest release tag; pass --version or check network access"
    if [[ "$effective_url" =~ /releases/tag/([^/?#]+)$ ]]; then
        printf '%s\n' "${BASH_REMATCH[1]}"
    else
        die "could not parse the latest release tag from: $effective_url"
    fi
}

download_file() {
    local url="$1" destination="$2"
    curl -fsSL --proto '=https' --retry 3 --retry-delay 2 --connect-timeout 15 \
        -o "$destination" "$url" \
        || die "failed to download $url"
}

verify_checksum() {
    local file="$1" sums="$2" strict_name="$3"
    local name actual expected

    name="$(basename -- "$file")"
    actual="$(sha256sum -- "$file" | awk '{print $1}')"
    [[ -n "$actual" ]] || die "failed to compute SHA-256 for $file"

    expected="$(
        awk -v name="$name" '
            $2 == name || $2 == ("./" name) { print tolower($1) }
        ' "$sums" | sort -u
    )"

    if [[ -z "$expected" ]]; then
        if (( strict_name )); then
            die "no checksum entry for $name in $sums"
        fi
        if awk -v actual="$actual" '
            { hashes[tolower($1)] = 1 }
            END { exit (actual in hashes) ? 0 : 1 }
        ' "$sums"; then
            echo "Checksum verified: $name"
            return 0
        fi
        die "no checksum entry in $sums matches $name ($actual)"
    fi

    if [[ "$(printf '%s\n' "$expected" | wc -l)" -ne 1 ]]; then
        die "ambiguous checksum entries for $name in $sums"
    fi
    if [[ "$actual" != "$expected" ]]; then
        die "checksum mismatch for $name: expected $expected, got $actual"
    fi
    echo "Checksum verified: $name"
}

extract_release_archive() {
    local archive="$1" destination="$2"

    mkdir -p "$destination"
    tar -xzf "$archive" -C "$destination" \
        || die "failed to extract archive: $archive"

    BINARY="$(find "$destination" -maxdepth 3 -type f -name jshell -print -quit)"
    [[ -n "$BINARY" ]] || die "archive does not contain a jshell binary: $archive"

    local stage_dir
    stage_dir="$(dirname -- "$BINARY")"
    LICENSE_FILE="$stage_dir/LICENSE"
    OFL_FILE="$stage_dir/THIRD_PARTY_LICENSES/OFL-1.1.txt"
    NOTICE_FILE="$stage_dir/THIRD_PARTY_LICENSES/Noto-CJK-SOURCE.zh-CN.md"

    local file
    for file in "$BINARY" "$LICENSE_FILE" "$OFL_FILE" "$NOTICE_FILE"; do
        [[ -s "$file" ]] || die "release archive is missing required file: $file"
    done
}

fetch_raw_asset() {
    local relative_path="$1" destination="$2"
    [[ -n "$ASSET_TAG" && "$ASSET_TAG" =~ ^[0-9A-Za-z._-]+$ ]] || return 1
    command -v curl >/dev/null 2>&1 || return 1
    curl -fsSL --proto '=https' --retry 2 --retry-delay 1 --connect-timeout 10 \
        -o "$destination" "${RAW_BASE}/${ASSET_TAG}/${relative_path}"
}

prepare_desktop_assets() {
    local repo_desktop="$REPO_ROOT/assets/jshell.desktop"
    local repo_icon="$REPO_ROOT/assets/icons/jshell.png"

    if [[ -f "$repo_desktop" ]]; then
        DESKTOP_SRC="$repo_desktop"
    else
        local desktop_tmp="$TMP_DIR/jshell.desktop"
        if fetch_raw_asset "assets/jshell.desktop" "$desktop_tmp" && [[ -s "$desktop_tmp" ]]; then
            DESKTOP_SRC="$desktop_tmp"
        else
            warn "could not obtain assets/jshell.desktop; desktop entry will not be installed"
        fi
    fi

    if [[ -f "$repo_icon" ]]; then
        ICON_SRC="$repo_icon"
    else
        local icon_tmp="$TMP_DIR/jshell.png"
        if fetch_raw_asset "assets/icons/jshell.png" "$icon_tmp" && [[ -s "$icon_tmp" ]]; then
            ICON_SRC="$icon_tmp"
        else
            warn "could not obtain assets/icons/jshell.png; application icon will not be installed"
        fi
    fi
}

find_missing_libs() {
    local binary="$1"
    { ldd "$binary" 2>&1 || true; } | awk '
        /=> not found/ { print $1 }
        /^[[:space:]]*not found/ { print $1 }
    '
}

detect_package_manager() {
    if command -v pacman >/dev/null 2>&1; then
        echo "pacman"
    elif command -v apt-get >/dev/null 2>&1; then
        echo "apt"
    elif command -v dnf >/dev/null 2>&1; then
        echo "dnf"
    elif command -v zypper >/dev/null 2>&1; then
        echo "zypper"
    fi
}

runtime_packages() {
    local pm="$1"
    RUNTIME_PACKAGES=()
    case "$pm" in
        pacman)
            RUNTIME_PACKAGES=(
                libxcb libxkbcommon libxkbcommon-x11 mesa wayland
            )
            ;;
        apt)
            RUNTIME_PACKAGES=(
                libxcb1 libxkbcommon0 libxkbcommon-x11-0 libgl1 libegl1
                libwayland-client0
            )
            ;;
        dnf)
            RUNTIME_PACKAGES=(
                libxcb libxkbcommon libxkbcommon-x11 mesa-libGL mesa-libEGL
                libwayland-client
            )
            ;;
        zypper)
            RUNTIME_PACKAGES=(
                libxcb1 libxkbcommon0 libxkbcommon-x11-0 Mesa-libGL1
                Mesa-libEGL1 libwayland-client0
            )
            ;;
        *)
            return 1
            ;;
    esac
}

deps_command() {
    local pm
    pm="$(detect_package_manager)"
    if [[ -z "$pm" ]] || ! runtime_packages "$pm"; then
        echo "Install XCB, xkbcommon/xkbcommon-x11, Wayland, and OpenGL runtime libraries (plus a D-Bus session bus for tray support) with your package manager."
        return 0
    fi
    case "$pm" in
        pacman)
            printf 'sudo pacman -S --needed %s\n' "${RUNTIME_PACKAGES[*]}"
            ;;
        apt)
            printf 'sudo apt-get update && sudo apt-get install -y --no-install-recommends %s\n' "${RUNTIME_PACKAGES[*]}"
            ;;
        dnf)
            printf 'sudo dnf install -y %s\n' "${RUNTIME_PACKAGES[*]}"
            ;;
        zypper)
            printf 'sudo zypper --non-interactive install %s\n' "${RUNTIME_PACKAGES[*]}"
            ;;
    esac
}

install_runtime_deps() {
    local pm
    pm="$(detect_package_manager)"
    if [[ -z "$pm" ]] || ! runtime_packages "$pm"; then
        die "no supported package manager found; install runtime libraries manually: $(deps_command)"
    fi
    if (( DRY_RUN )); then
        echo "Would run: $(deps_command)"
        return 0
    fi

    if [[ "$pm" == "apt" ]]; then
        run_as_root apt-get update
        runtime_packages "$pm"
    fi

    case "$pm" in
        pacman)
            run_as_root pacman -S --needed --noconfirm "${RUNTIME_PACKAGES[@]}"
            ;;
        apt)
            run_as_root env DEBIAN_FRONTEND=noninteractive \
                apt-get install -y --no-install-recommends "${RUNTIME_PACKAGES[@]}"
            ;;
        dnf)
            run_as_root dnf install -y "${RUNTIME_PACKAGES[@]}"
            ;;
        zypper)
            run_as_root zypper --non-interactive install "${RUNTIME_PACKAGES[@]}"
            ;;
    esac
}

check_runtime_dependencies() {
    local binary="$1" missing
    if (( SKIP_DEPS_CHECK )); then
        return 0
    fi
    if ! command -v ldd >/dev/null 2>&1; then
        warn "ldd not found; skipping runtime shared-library check"
        return 0
    fi

    missing="$(find_missing_libs "$binary")"
    if [[ -z "$missing" ]]; then
        return 0
    fi

    echo "Missing shared libraries:" >&2
    while IFS= read -r lib; do
        [[ -n "$lib" ]] && echo "  $lib" >&2
    done <<< "$missing"

    if (( INSTALL_DEPS )); then
        info "Installing runtime dependencies"
        install_runtime_deps
        missing="$(find_missing_libs "$binary")"
        if [[ -n "$missing" ]]; then
            while IFS= read -r lib; do
                [[ -n "$lib" ]] && echo "  $lib" >&2
            done <<< "$missing"
            die "runtime libraries are still missing after package installation"
        fi
        return 0
    fi

    echo "Install them with:" >&2
    deps_command | sed 's/^/  /' >&2
    die "missing runtime libraries (install them or rerun with --install-deps)"
}

install_file() {
    local source="$1" destination="$2" mode="$3"
    if (( NEED_ROOT )); then
        if ! run_as_root install -Dm"$mode" -- "$source" "$destination"; then
            die "failed to install $destination"
        fi
    else
        if ! install -Dm"$mode" -- "$source" "$destination"; then
            die "failed to install $destination"
        fi
    fi
}

print_plan() {
    local source_description source_detail=""
    case "$MODE" in
        release)
            source_description="GitHub release $TAG"
            source_detail="  URL: $RELEASE_URL"
            ;;
        archive)
            source_description="local archive $ARCHIVE"
            if [[ -n "$CHECKSUM" ]]; then
                source_detail="  checksum: $CHECKSUM"
            else
                source_detail="  checksum: none found (archive will not be verified)"
            fi
            ;;
        build)
            source_description="local source checkout $REPO_ROOT (cargo build --locked --release)"
            ;;
    esac

    echo "JShell Linux installer plan"
    echo "  source: $source_description"
    [[ -n "$source_detail" ]] && echo "$source_detail"
    echo "  prefix: $PREFIX"
    echo "  binary: $BIN_DIR/jshell"
    echo "  desktop: $DATA_DIR/applications/jshell.desktop"
    echo "  icon: $DATA_DIR/icons/hicolor/256x256/apps/jshell.png"
    echo "  licenses: $DATA_DIR/licenses/jshell/"
    if (( SKIP_DEPS_CHECK )); then
        echo "  runtime dependency check: skipped"
    else
        echo "  runtime dependency check: enabled"
    fi
    if (( INSTALL_DEPS )); then
        echo "  missing runtime dependencies: install automatically"
    fi
    echo "Dry run: no files were changed."
}

# Parse command line arguments.
while (( $# > 0 )); do
    case "$1" in
        --version)
            (( $# >= 2 )) || die "--version requires a value"
            VERSION_SPEC="$2"
            VERSION_SET=1
            shift 2
            ;;
        --archive)
            (( $# >= 2 )) || die "--archive requires a path"
            if [[ "$MODE" == "build" ]]; then
                die "--archive cannot be combined with --build"
            fi
            MODE="archive"
            ARCHIVE="$2"
            shift 2
            ;;
        --checksum)
            (( $# >= 2 )) || die "--checksum requires a path"
            CHECKSUM="$2"
            shift 2
            ;;
        --build)
            if [[ "$MODE" == "archive" ]]; then
                die "--build cannot be combined with --archive"
            fi
            MODE="build"
            shift
            ;;
        --user)
            if (( SCOPE_SET )) && [[ "$SCOPE" != "user" ]]; then
                die "--user and --system cannot be combined"
            fi
            SCOPE="user"
            SCOPE_SET=1
            shift
            ;;
        --system)
            if (( SCOPE_SET )) && [[ "$SCOPE" != "system" ]]; then
                die "--user and --system cannot be combined"
            fi
            SCOPE="system"
            SCOPE_SET=1
            shift
            ;;
        --prefix)
            (( $# >= 2 )) || die "--prefix requires a path"
            PREFIX_ARG="$2"
            shift 2
            ;;
        --install-deps)
            INSTALL_DEPS=1
            shift
            ;;
        --skip-deps-check)
            SKIP_DEPS_CHECK=1
            shift
            ;;
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            die "unknown option: $1 (try --help)"
            ;;
    esac
done

if (( SCOPE_SET )) && [[ -n "$PREFIX_ARG" ]]; then
    die "--prefix cannot be combined with --user or --system"
fi
if (( VERSION_SET )) && [[ "$MODE" != "release" ]]; then
    die "--version is only valid when installing a GitHub release"
fi
if [[ -n "$CHECKSUM" && "$MODE" != "archive" ]]; then
    die "--checksum requires --archive"
fi

check_linux

if [[ -n "$PREFIX_ARG" ]]; then
    PREFIX="$PREFIX_ARG"
elif [[ "$SCOPE" == "system" ]]; then
    PREFIX="/usr/local"
else
    [[ -n "${HOME:-}" ]] || die "HOME is not set; pass --prefix"
    PREFIX="${HOME}/.local"
fi

[[ "$PREFIX" == /* ]] || die "install prefix must be an absolute path: $PREFIX"
[[ "$PREFIX" != "/" ]] || die "refusing to install directly into '/'; choose a prefix such as /usr/local"
while [[ "$PREFIX" == */ ]]; do
    PREFIX="${PREFIX%/}"
done
BIN_DIR="$PREFIX/bin"
DATA_DIR="$PREFIX/share"
NEED_ROOT=0
if [[ "$SCOPE" == "system" ]]; then
    NEED_ROOT=1
    if (( ! DRY_RUN && EUID != 0 )) && ! command -v sudo >/dev/null 2>&1; then
        die "--system requires root privileges or sudo"
    fi
elif (( ! DRY_RUN )) && ! is_prefix_writable; then
    die "install prefix '$PREFIX' is not writable; use --system for /usr/local or a writable --prefix"
fi

case "$MODE" in
    release)
        require_cmd curl
        check_release_arch
        if (( ! SKIP_DEPS_CHECK )); then
            check_glibc_baseline
        fi
        if [[ "$VERSION_SPEC" == "latest" ]]; then
            TAG="$(resolve_latest_tag)"
        elif [[ "$VERSION_SPEC" =~ ^v[0-9][0-9A-Za-z._-]*$ ]]; then
            TAG="$VERSION_SPEC"
        elif [[ "$VERSION_SPEC" =~ ^[0-9][0-9A-Za-z._-]*$ ]]; then
            TAG="v$VERSION_SPEC"
        else
            die "invalid version '$VERSION_SPEC' (expected e.g. v1.0.2 or 1.0.2)"
        fi
        ASSET_TAG="$TAG"
        RELEASE_URL="${RELEASE_BASE}/${TAG}/jshell-${TAG}-linux-x86_64.tar.gz"
        ;;
    archive)
        [[ -f "$ARCHIVE" ]] || die "archive not found: $ARCHIVE"
        ARCHIVE="$(realpath -- "$ARCHIVE")"
        if [[ -n "$CHECKSUM" ]]; then
            [[ -f "$CHECKSUM" ]] || die "checksum file not found: $CHECKSUM"
            CHECKSUM="$(realpath -- "$CHECKSUM")"
        else
            sibling_checksum="$(dirname -- "$ARCHIVE")/SHA256SUMS"
            if [[ -f "$sibling_checksum" ]]; then
                CHECKSUM="$sibling_checksum"
            fi
        fi
        archive_name="$(basename -- "$ARCHIVE")"
        if [[ "$archive_name" =~ ^jshell-(.+)-linux-x86_64\.tar\.gz$ ]]; then
            ASSET_TAG="${BASH_REMATCH[1]}"
        fi
        TAG="${ASSET_TAG:-local archive}"
        ;;
    build)
        [[ -f "$REPO_ROOT/Cargo.toml" ]] \
            || die "--build must be run from a JShell source checkout"
        local_version="$(awk -F '"' '/^version[[:space:]]*=/ { print $2; exit }' "$REPO_ROOT/Cargo.toml")"
        [[ -n "$local_version" ]] || die "could not determine the package version from Cargo.toml"
        TAG="v${local_version}"
        ;;
esac

if (( DRY_RUN )); then
    print_plan
    exit 0
fi

require_cmd install
require_cmd sha256sum
require_cmd tar
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/jshell-install.XXXXXX")"

case "$MODE" in
    release)
        info "Downloading JShell $TAG from GitHub Releases"
        asset_name="jshell-${TAG}-linux-x86_64.tar.gz"
        download_file "$RELEASE_URL" "$TMP_DIR/$asset_name"
        download_file "${RELEASE_BASE}/${TAG}/SHA256SUMS" "$TMP_DIR/SHA256SUMS"
        verify_checksum "$TMP_DIR/$asset_name" "$TMP_DIR/SHA256SUMS" 1
        extract_release_archive "$TMP_DIR/$asset_name" "$TMP_DIR/extract"
        ;;
    archive)
        info "Installing from local archive: $ARCHIVE"
        if [[ -n "$CHECKSUM" ]]; then
            verify_checksum "$ARCHIVE" "$CHECKSUM" 0
        else
            warn "no SHA256SUMS file found for $ARCHIVE; skipping checksum verification"
        fi
        extract_release_archive "$ARCHIVE" "$TMP_DIR/extract"
        ;;
    build)
        require_cmd cargo
        info "Building JShell $TAG from source (cargo build --locked --release)"
        if ! (cd -- "$REPO_ROOT" && cargo build --locked --release); then
            die "cargo build failed; ensure the Rust toolchain and GPUI build dependencies are installed"
        fi
        target_directory="$(cargo_target_directory)"
        BINARY="$target_directory/release/jshell"
        LICENSE_FILE="$REPO_ROOT/LICENSE"
        OFL_FILE="$REPO_ROOT/assets/fonts/OFL-1.1.txt"
        NOTICE_FILE="$REPO_ROOT/assets/fonts/SOURCE.zh-CN.md"
        local_file=""
        for local_file in "$BINARY" "$LICENSE_FILE" "$OFL_FILE" "$NOTICE_FILE"; do
            [[ -s "$local_file" ]] || die "source checkout is missing required file: $local_file"
        done
        ;;
esac

check_runtime_dependencies "$BINARY"
prepare_desktop_assets

info "Installing JShell $TAG to $PREFIX"
install_file "$BINARY" "$BIN_DIR/jshell" 755
install_file "$LICENSE_FILE" "$DATA_DIR/licenses/jshell/LICENSE" 644
install_file "$OFL_FILE" "$DATA_DIR/licenses/jshell/OFL-1.1.txt" 644
install_file "$NOTICE_FILE" "$DATA_DIR/licenses/jshell/Noto-CJK-SOURCE.zh-CN.md" 644
if [[ -n "$DESKTOP_SRC" ]]; then
    install_file "$DESKTOP_SRC" "$DATA_DIR/applications/jshell.desktop" 644
fi
if [[ -n "$ICON_SRC" ]]; then
    install_file "$ICON_SRC" "$DATA_DIR/icons/hicolor/256x256/apps/jshell.png" 644
fi

echo
echo "Installed JShell $TAG"
echo "  binary: $BIN_DIR/jshell"
case ":${PATH:-}:" in
    *":$BIN_DIR:"*) ;;
    *)
        echo "note: $BIN_DIR is not in PATH; run $BIN_DIR/jshell or add it to PATH."
        ;;
esac
