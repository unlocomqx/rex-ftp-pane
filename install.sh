#!/bin/sh
# Install FTP Pane for Rex.
#   ./install.sh           clone or update ~/.local/share/rex-ftp-pane and use it
#   ./install.sh --link    use this folder in place (for development)
set -eu

REPO="https://github.com/unlocomqx/rex-ftp-pane.git"
CONFIG="${XDG_CONFIG_HOME:-$HOME/.config}/rex"
LINE='require("rex_ftp_pane").setup()'
DIR="${XDG_DATA_HOME:-$HOME/.local/share}/rex-ftp-pane"
MODE="install"

for arg in "$@"; do
	case "$arg" in
	--link) MODE="link" ;;
	-h | --help)
		echo "usage: install.sh [--link]"
		echo "  --link  use this clone instead of one in ~/.local/share"
		exit 0
		;;
	*)
		echo "unknown option: $arg" >&2
		exit 2
		;;
	esac
done

say() { printf '\033[1m==>\033[0m %s\n' "$1"; }
die() {
	printf '\033[31merror:\033[0m %s\n' "$1" >&2
	exit 1
}

[ "$(uname -s)" = "Darwin" ] || die "FTP Pane needs macOS (it keeps passwords in the Keychain)."
command -v rex >/dev/null 2>&1 || die "rex not found. Install Rex first and make sure 'rex' is on your PATH."
case "$(rex version | head -n 1)" in
"rex 0."* | "rex 1.0."*) die "FTP Pane needs Rex server 1.1.0-preview.4 or later. In Rex: Settings > Server > Server Version, choose Preview." ;;
esac

if command -v lftp >/dev/null 2>&1 || [ -x /opt/homebrew/bin/lftp ] || [ -x /usr/local/bin/lftp ]; then
	say "lftp found"
elif command -v brew >/dev/null 2>&1; then
	say "Installing lftp with Homebrew"
	brew install lftp
else
	die "lftp not found and Homebrew is missing. Install lftp, then run this again."
fi

if [ "$MODE" = "link" ]; then
	DIR=$(cd "$(dirname "$0")" && pwd)
	[ -d "$DIR/lua/rex_ftp_pane" ] || die "--link must run from a clone of the plugin."
elif [ -d "$DIR/.git" ]; then
	say "Updating $DIR"
	git -C "$DIR" pull --ff-only
else
	say "Cloning into $DIR"
	git clone --depth 1 "$REPO" "$DIR"
fi

mkdir -p "$CONFIG"
TARGET="$CONFIG/rex_ftp_pane"
if [ -e "$TARGET" ] && [ ! -L "$TARGET" ]; then
	die "$TARGET exists and isn't a link. Move it away, then run this again."
fi
ln -sfn "$DIR/lua/rex_ftp_pane" "$TARGET"
say "Linked $TARGET"

if grep -qs 'rex_ftp_pane' "$CONFIG/init.lua"; then
	say "init.lua already loads it"
else
	printf '\n%s\n' "$LINE" >>"$CONFIG/init.lua"
	say "Added to $CONFIG/init.lua: $LINE"
fi

rex config reload >/dev/null
say "Done. In Rex, open the command palette and run: FTP: Open panel"
