#!/bin/sh
# Installs agentd, the server Handy and handy.nvim talk to, then runs `agentd setup`:
#   curl -fsSL https://handy.yashanand.dev/install | sh
#   curl -fsSL https://handy.yashanand.dev/install | sh -s -- https://my-machine.example.ts.net
# The argument is where your phone reaches this machine; setup then prints a QR code to pair.
set -eu

case "$(uname -s)" in
Linux) ;;
*) echo "agentd runs on Linux for now (this is $(uname -s))" >&2; exit 1 ;;
esac
case "$(uname -m)" in
x86_64 | amd64) arch=amd64 ;;
aarch64 | arm64) arch=arm64 ;;
*) echo "No agentd build for $(uname -m)" >&2; exit 1 ;;
esac

base=https://github.com/yashanand1910/handy/releases/download/agentd
bin=${AGENTD_BIN:-$HOME/.local/bin}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

echo "Downloading agentd (linux/$arch)"
curl -fsSL "$base/agentd-linux-$arch" -o "$tmp/agentd-linux-$arch"
curl -fsSL "$base/SHA256SUMS" -o "$tmp/SHA256SUMS"
(cd "$tmp" && grep " agentd-linux-$arch\$" SHA256SUMS | sha256sum -c - >/dev/null) || { echo "Checksum mismatch" >&2; exit 1; }
mkdir -p "$bin"
install -m 755 "$tmp/agentd-linux-$arch" "$bin/agentd"
echo "Installed $bin/agentd"

command -v claude >/dev/null 2>&1 || [ -x "$HOME/.local/bin/claude" ] ||
    echo "Claude Code isn't installed: curl -fsSL https://claude.ai/install.sh | bash" >&2

"$bin/agentd" setup "$@"

case ":$PATH:" in
*":$bin:"*) ;;
*) echo "
$bin isn't on your PATH: run agentd as $bin/agentd, or add it to PATH" ;;
esac
