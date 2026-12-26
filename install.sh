#!/usr/bin/env bash
# Install or upgrade (Debian/Ubuntu, or a dnf-based system). Run as root:
#   sudo bash install.sh
# Upgrading from version 1 keeps your selection, settings and WARP account. The old
# version is stopped only after the new config has been built and checked.
set -uo pipefail

SRC="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
WM_ROOT="${WM_ROOT:-/opt/warp-manager}"
TARGET="$WM_ROOT"
for lib in env catalog accounts engine redirect health svctest gemini dns preset system; do
    # shellcheck source=/dev/null
    source "$SRC/lib/$lib.sh"
done
require_root
has_cmd systemctl || die "This needs systemd."

log_step "Installing packages..."
if has_cmd apt-get; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq && apt-get install -y -qq nftables curl jq iproute2 ca-certificates util-linux dnsutils \
        || die "Package installation failed."
elif has_cmd dnf; then
    dnf install -y -q nftables curl jq iproute util-linux bind-utils || die "Package installation failed."
else
    die "Unsupported package manager."
fi

ensure_dirs
engine_install
wgcf_install

upgrade=0
[[ -f "$TARGET/lib/singbox.sh" ]] && v1_present && upgrade=1

if (( upgrade )); then
    log_step "Version 1 found: preparing the new config while it keeps running..."
    v1_import_data "$SRC/data/providers"
    # build against the new catalogue before anything old is stopped
    WM_ROOT="$SRC"
    accounts_ensure 1 || die "No WARP account available. Nothing was changed."
    rulesets_refresh
    candidate="$(engine_prepare)" || die "The new config is not valid. Nothing was changed."
    rm -f "$candidate"
    WM_ROOT="$TARGET"
    log_step "Stopping version 1..."
    v1_stop
    rm -rf "$TARGET.v1" && mv "$TARGET" "$TARGET.v1" || die "Cannot move the old version aside."
fi

log_step "Copying files to $TARGET..."
rm -rf "$TARGET/bin" "$TARGET/lib" "$TARGET/data"
mkdir -p "$TARGET" && cp -R "$SRC/bin" "$SRC/lib" "$SRC/data" "$TARGET/" || die "Copy failed."
chmod +x "$TARGET/bin/wm"
ln -sf "$TARGET/bin/wm" /usr/local/bin/wm
ln -sf "$TARGET/bin/wm" /usr/local/bin/warp-manager

# a fresh server starts with a small, useful selection
if [[ ! -e "$WM_ENABLED_FILE" ]]; then
    for id in google-ai openai claude grok perplexity copilot; do service_enable "$id"; done
fi

accounts_ensure 2 || die "No WARP account could be registered. Import one: wm account import FILE, then: wm apply"
engine_apply || die "The engine did not start. Traffic is direct. See: journalctl -u $WM_SERVICE"

if gemini_gate; then
    log_step "Looking for a WARP exit that opens Gemini (can take a few minutes)..."
    gemini_find || true            # not fatal: the other services work anyway
fi

log_info "Done. Open the menu with: sudo wm"
if [[ -t 0 && -t 1 ]]; then exec /usr/local/bin/wm; fi
