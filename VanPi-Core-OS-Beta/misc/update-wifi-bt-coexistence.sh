#!/bin/sh
set -eu

if [ "$(id -u)" -ne 0 ]; then
    echo "Run the Wi-Fi/Bluetooth updater as root." >&2
    exit 1
fi

source_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
hook="$source_dir/wifi-bt-coexistence.py"
dispatcher_dir=/etc/NetworkManager/dispatcher.d
old_hook="$dispatcher_dir/70-vanpi-wifi-bt-coexistence"
destination=/usr/local/sbin/vanpi-wifi-bt-coexistence
service=vanpi-ble-priority.service
alternative=cyfmac43455-sdio.bin
firmware_dir=/lib/firmware/cypress
firmware_link="$firmware_dir/$alternative"
firmware="$firmware_dir/cyfmac43455-sdio-standard.bin"
release_firmware=cyfmac43455-sdio-vanpi-7.45.265.bin
release_license=cyfmac43455-sdio-vanpi-7.45.265.LICENSE
firmware_hash=d608f866582519c0a28d86db43040f4f1b98dd1d153e72e9752586546b4a36c3

compatible=/proc/device-tree/compatible
if [ ! -r "$compatible" ]; then
    exit 0
fi
board=$(tr '\000' '\n' < "$compatible" | sed -n '1p')
case "$board" in
    raspberrypi,4-model-b|raspberrypi,5-model-b) ;;
    *) exit 0 ;;
esac

firmware_matches() {
    [ -r "$1" ] && printf '%s  %s\n' "$firmware_hash" "$1" | sha256sum --check --status
}

priority=50
if ! firmware_matches "$firmware"; then
    firmware="$firmware_dir/$release_firmware"
    priority=40
    if [ ! -r "$source_dir/$release_license" ]; then
        echo "Missing license notice for the bundled BCM43455 firmware." >&2
        exit 1
    fi
    if ! firmware_matches "$firmware"; then
        bundled_firmware="$source_dir/$release_firmware"
        if ! firmware_matches "$bundled_firmware"; then
            echo "Missing or invalid bundled BCM43455 firmware 7.45.265 (FWID 01-b677b91b)." >&2
            exit 1
        fi
        install -d -m 0755 "$firmware_dir"
        temporary=$(mktemp "$firmware_dir/.vanpi-firmware.XXXXXX")
        trap 'rm -f -- "$temporary"' EXIT
        install -o root -g root -m 0644 "$bundled_firmware" "$temporary"
        mv -fT -- "$temporary" "$firmware"
        trap - EXIT
        echo "Installed BCM43455 firmware 7.45.265 (FWID 01-b677b91b)."
    fi
    if ! cmp -s -- "$source_dir/$release_license" "$firmware_dir/$release_license"; then
        install -o root -g root -m 0644 "$source_dir/$release_license" "$firmware_dir/$release_license"
    fi
fi

alternatives=$(LC_ALL=C update-alternatives --query "$alternative" 2>/dev/null || :)
registered_link=$(printf '%s\n' "$alternatives" | sed -n 's/^Link: //p')
if [ -n "$registered_link" ]; then
    if [ "$(realpath -m -- "$(dirname "$registered_link")")" != "$(realpath -m -- "$firmware_dir")" ] ||
        [ "$(basename "$registered_link")" != "$alternative" ]; then
        echo "Unexpected master link for the BCM43455 firmware: $registered_link" >&2
        exit 1
    fi
    firmware_link=$registered_link
fi
if ! printf '%s\n' "$alternatives" | grep -Fxq "Alternative: $firmware"; then
    update-alternatives --install "$firmware_link" "$alternative" "$firmware" "$priority"
fi
update-alternatives --force --set "$alternative" "$firmware"
if ! firmware_matches "$firmware_link"; then
    echo "The selected BCM43455 firmware does not match version 7.45.265." >&2
    exit 1
fi

# Preserve the Raspberry Pi driver's board-specific firmware lookup even if
# an older or incomplete firmware package did not provide the symlink.
driver_dir=/lib/firmware/brcm
driver_firmware="$driver_dir/brcmfmac43455-sdio.$board.bin"
if ! firmware_matches "$driver_firmware"; then
    install -d -m 0755 "$driver_dir"
    ln -sfnT -- "../cypress/$alternative" "$driver_firmware"
fi

if systemctl is-active --quiet "$service"; then
    systemctl stop "$service"
fi
install -D -o root -g root -m 0755 "$hook" "$destination"
install -D -o root -g root -m 0644 "$source_dir/$service" "/etc/systemd/system/$service"
systemctl daemon-reload
rm -f -- "$old_hook"
"$destination" wlan0 reset
if "$destination" wlan0 check; then
    "$destination" wlan0 reset
else
    result=$?
    if [ "$result" -ne 2 ]; then
        exit "$result"
    fi
    echo "The firmware selection takes effect after reboot."
fi
