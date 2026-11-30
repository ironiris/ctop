#!/bin/sh
set -eu

REPOSITORY=https://github.com/ironiris/iristop
PREFIX=${PREFIX:-}
PREFIX_EXPLICIT=0
[ -n "$PREFIX" ] && PREFIX_EXPLICIT=1
BINDIR=${IRISTOP_BINDIR:-}
BINDIR_EXPLICIT=0
[ -n "$BINDIR" ] && BINDIR_EXPLICIT=1
BACKEND=${IRISTOP_BACKEND:-auto}
SOURCE=${IRISTOP_SOURCE:-main}
DESTDIR=${DESTDIR:-}
SUDO_AUTHENTICATED=0
SUDO_AUTH_FAILED=0

usage() {
    cat <<'EOF'
Usage: install.sh [--prefix DIR|--bindir DIR] [--backend auto|none|nvidia|vulkan|both]

Downloads a fresh source archive from the selected channel, builds it, and
updates the installed executable. The default channel is the latest main commit.

Options:
  --prefix DIR       install as DIR/bin/iristop (default: existing /usr/bin/iristop, else /usr/local/bin)
  --bindir DIR       install as DIR/iristop (for a custom service executable path)
  --backend NAME     choose GPU backend (default: auto)
  --source CHANNEL   main or release (default: main)
  -h, --help         show this help

Environment:
  PREFIX             same as --prefix
  IRISTOP_BINDIR        same as --bindir
  IRISTOP_BACKEND       same as --backend
  IRISTOP_SOURCE        same as --source
  DESTDIR            staging root for packaging
EOF
}

while [ $# -gt 0 ]; do
    case $1 in
        --prefix)
            [ $# -ge 2 ] || { echo "--prefix requires a directory" >&2; exit 2; }
            PREFIX=$2
            PREFIX_EXPLICIT=1
            shift
            ;;
        --prefix=*) PREFIX=${1#*=}; PREFIX_EXPLICIT=1 ;;
        --bindir)
            [ $# -ge 2 ] || { echo "--bindir requires a directory" >&2; exit 2; }
            BINDIR=$2
            BINDIR_EXPLICIT=1
            shift
            ;;
        --bindir=*) BINDIR=${1#*=}; BINDIR_EXPLICIT=1 ;;
        --backend)
            [ $# -ge 2 ] || { echo "--backend requires a name" >&2; exit 2; }
            BACKEND=$2
            shift
            ;;
        --backend=*) BACKEND=${1#*=} ;;
        --source)
            [ $# -ge 2 ] || { echo "--source requires main or release" >&2; exit 2; }
            SOURCE=$2
            shift
            ;;
        --source=*) SOURCE=${1#*=} ;;
        -h|--help) usage; exit 0 ;;
        *) printf 'Unknown option: %s\n\n' "$1" >&2; usage >&2; exit 2 ;;
    esac
    shift
done

case $BACKEND in
    auto|none|nvidia|vulkan|both) ;;
    *) printf 'Invalid backend: %s\n' "$BACKEND" >&2; exit 2 ;;
esac
case $SOURCE in
    main|release) ;;
    *) printf 'Invalid source: %s (choose main or release)\n' "$SOURCE" >&2; exit 2 ;;
esac

if [ -z "$PREFIX" ]; then
    if [ -x /usr/bin/iristop ]; then PREFIX=/usr; else PREFIX=/usr/local; fi
fi

run_privileged() {
    if [ "$(id -u)" -eq 0 ]; then
        "$@"
    elif command -v sudo >/dev/null 2>&1; then
        sudo "$@"
    else
        echo "Root permission is required to install base build tools." >&2
        return 1
    fi
}

ensure_base_tools() {
    missing=
    for tool in curl gcc tar awk; do
        if ! command -v "$tool" >/dev/null 2>&1; then
            if [ -n "$missing" ]; then missing="$missing, "; fi
            missing="$missing$tool"
        fi
    done
    [ -n "$missing" ] || return 0
    echo "Installing missing base build tools: $missing"

    if command -v rpm-ostree >/dev/null 2>&1; then
        run_privileged rpm-ostree install --idempotent curl gcc tar gawk
        echo "A new OS deployment was created. Reboot, then rerun this installer." >&2
        exit 1
    elif command -v apt-get >/dev/null 2>&1; then
        run_privileged apt-get update
        run_privileged apt-get install -y curl gcc tar gawk
    elif command -v dnf >/dev/null 2>&1; then
        run_privileged dnf install -y curl gcc tar gawk
    elif command -v yum >/dev/null 2>&1; then
        run_privileged yum install -y curl gcc tar gawk
    elif command -v pacman >/dev/null 2>&1; then
        run_privileged pacman -Sy --needed --noconfirm curl gcc tar gawk
    elif command -v zypper >/dev/null 2>&1; then
        run_privileged zypper --non-interactive install curl gcc tar gawk
    elif command -v apk >/dev/null 2>&1; then
        run_privileged apk add --no-cache curl gcc tar gawk
    else
        printf 'Missing tools: %s. Install them with your OS package manager, then rerun.\n' "$missing" >&2
        exit 1
    fi

    for tool in curl gcc tar awk; do
        command -v "$tool" >/dev/null 2>&1 || {
            printf 'Package installation did not provide required command: %s\n' "$tool" >&2
            exit 1
        }
    done
}

ensure_base_tools

TMP=$(mktemp -d "${TMPDIR:-/tmp}/iristop-install.XXXXXX")
trap 'rm -rf "$TMP"' EXIT HUP INT TERM

if [ "$SOURCE" = main ]; then
    echo "Downloading a fresh archive of the latest iristop main source."
    SOURCE_URL="$REPOSITORY/archive/refs/heads/main.tar.gz"
else
    printf 'Checking the latest iristop release...\n'
    curl -fsSL "https://api.github.com/repos/ironiris/iristop/releases/latest" -o "$TMP/release.json"
    RELEASE=$(awk -F '"' '/"tag_name"[[:space:]]*:/ { print $4; exit }' "$TMP/release.json")
    case $RELEASE in
        v[0-9]*) ;;
        *) printf 'Could not determine a valid latest release tag: %s\n' "$RELEASE" >&2; exit 1 ;;
    esac
    echo "Downloading iristop $RELEASE source."
    SOURCE_URL="$REPOSITORY/archive/refs/tags/$RELEASE.tar.gz"
fi
curl -fsSL "$SOURCE_URL" -o "$TMP/iristop.tar.gz"
mkdir "$TMP/source"
tar -xzf "$TMP/iristop.tar.gz" -C "$TMP/source"
BUILD_SCRIPT=$(find "$TMP/source" -type f -name build-iristop.sh -print -quit)
[ -n "$BUILD_SCRIPT" ] || { echo "Could not find build-iristop.sh in the source archive." >&2; exit 1; }
ROOT=$(dirname -- "$BUILD_SCRIPT")

"$ROOT/build-iristop.sh" --backend "$BACKEND"
BINARY="$ROOT/iristop"
if [ "$PREFIX_EXPLICIT" -eq 1 ] && [ "$BINDIR_EXPLICIT" -eq 1 ]; then
    echo "Choose either --prefix or --bindir, not both." >&2
    exit 2
fi
if [ -n "$BINDIR" ]; then
    TARGET="$DESTDIR$BINDIR/iristop"
else
    TARGET="$DESTDIR$PREFIX/bin/iristop"
fi

install_binary() {
    staged="$TARGET.new.$$"
    if [ -n "$DESTDIR" ]; then
        install -D -m 755 "$BINARY" "$staged"
        mv -f "$staged" "$TARGET"
    elif install -D -m 755 "$BINARY" "$staged" 2>/dev/null; then
        mv -f "$staged" "$TARGET"
    elif command -v sudo >/dev/null 2>&1; then
        echo "Elevated permission is needed to update $TARGET."
        if [ "$SUDO_AUTHENTICATED" -eq 0 ]; then
            if ! sudo -v; then
                SUDO_AUTH_FAILED=1
                echo "Could not authenticate with sudo. Run this installer in an interactive terminal." >&2
                return 1
            fi
            SUDO_AUTHENTICATED=1
        fi
        sudo install -D -m 755 "$BINARY" "$staged" && sudo mv -f "$staged" "$TARGET"
    else
        return 1
    fi
}

if ! install_binary; then
    if [ "$SUDO_AUTH_FAILED" -eq 1 ]; then exit 1; fi
    if [ "$BINDIR_EXPLICIT" -eq 0 ] && [ "$PREFIX_EXPLICIT" -eq 0 ] && [ "$PREFIX" = /usr ]; then
        echo "Cannot update /usr/bin; falling back to /usr/local/bin."
        PREFIX=/usr/local
        TARGET="$DESTDIR$PREFIX/bin/iristop"
        install_binary || { echo "Installation to $TARGET failed." >&2; exit 1; }
    else
        printf 'Cannot update %s; choose a writable --prefix or configure sudo.\n' "$TARGET" >&2
        exit 1
    fi
fi

printf 'Installed %s to %s\n' "$($BINARY --version)" "$TARGET"
echo "Restart any running iristop process to use the updated executable."
