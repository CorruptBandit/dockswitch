#!/usr/bin/env bash

set -euo pipefail

# Everything is in main, called on the last line, so a download of this script
# that is cut short runs nothing.
main() {

    REPO="https://raw.githubusercontent.com/CorruptBandit/dockswitch/main"
    BINARY_DEST="${HOME}/.local/bin/DockSwitch"
    CONFIG_DEST="${HOME}/.config/dockswitch/config.json"
    PLIST_DEST="${HOME}/Library/LaunchAgents/com.dockswitch.plist"
    LOG_DIR="${HOME}/Library/Logs/dockswitch"
    LABEL="com.dockswitch"
    TMP_DIR="$(mktemp -d)"
    REMOVE_XCODE=false
    LOCAL=false

    for arg in "$@"; do
        case $arg in
        --remove-xcode-tools)
            REMOVE_XCODE=true
            ;;
        --local)
            LOCAL=true
            ;;
        *)
            echo "Unknown flag: $arg"
            echo "Usage: install.sh [--local] [--remove-xcode-tools]"
            exit 1
            ;;
        esac
    done

    cleanup() {
        rm -rf "${TMP_DIR}"
    }
    trap cleanup EXIT

    # Asks until the answer is a line printed by the command in $3 onwards (any
    # capitalisation), then prints that line as spelled there. The command runs
    # again for each answer, so a layout added meanwhile is accepted.
    ask_choice() {
        local prompt="${1}" hint="${2}" answer match
        shift 2
        while true; do
            read -rp "${prompt}: " answer </dev/tty || exit 1
            match="$("$@" | grep -ixF -- "${answer}" || true)"
            if [[ -n "${answer}" && -n "${match}" ]]; then
                echo "${match}"
                return
            fi
            echo "    ${hint}" >&2
        done
    }

    ask_layout() {
        ask_choice "${1}" \
            "Not one of your enabled layouts. Add it via System Settings → Keyboard → Input Sources → Edit → +" \
            "${TMP_DIR}/DockSwitch" layouts
    }

    ask_scroll() {
        ask_choice "${1}" "Must be 'natural' or 'standard'." printf 'natural\nstandard\n'
    }

    json_escape() {
        sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' <<<"${1}"
    }

    if ! xcode-select -p &>/dev/null; then
        echo "Xcode Command Line Tools not found."
        echo "A macOS dialog will open in another window asking you to install them."
        echo "Click 'Install' and wait for it to complete — this may take several minutes."
        echo "This script will continue automatically once the installation is done."
        echo ""
        xcode-select --install 2>/dev/null || true
        echo "Waiting for Xcode Command Line Tools installation to complete..."
        until xcode-select -p &>/dev/null; do
            sleep 5
        done
        echo "Xcode Command Line Tools installed."
    fi

    if [[ "${LOCAL}" == true ]]; then
        SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
        REPO_ROOT="$(dirname "${SCRIPT_DIR}")"
        echo "==> Using local sources..."
        cp "${REPO_ROOT}/src/DockSwitch.swift" "${TMP_DIR}/DockSwitch.swift"
        cp "${REPO_ROOT}/packaging/com.dockswitch.plist.template" "${TMP_DIR}/com.dockswitch.plist.template"
    else
        echo "==> Downloading sources..."
        curl -fsSL "${REPO}/src/DockSwitch.swift" -o "${TMP_DIR}/DockSwitch.swift"
        curl -fsSL "${REPO}/packaging/com.dockswitch.plist.template" -o "${TMP_DIR}/com.dockswitch.plist.template"
    fi

    echo "==> Building DockSwitch..."
    swiftc -O -framework Carbon -framework Foundation -framework IOKit \
        "${TMP_DIR}/DockSwitch.swift" \
        -o "${TMP_DIR}/DockSwitch"

    # Nothing on this Mac has been changed up to here, so a failed download or
    # build leaves an existing installation working.
    KEEP_CONFIG=false
    if [[ -f "${CONFIG_DEST}" ]] && "${TMP_DIR}/DockSwitch" check "${CONFIG_DEST}"; then
        read -rp "Keep these settings? (Y/n): " ANSWER </dev/tty
        [[ "${ANSWER}" == [nN]* ]] || KEEP_CONFIG=true
    fi

    if [[ "${KEEP_CONFIG}" == false ]]; then
        echo ""
        echo "==> Configuring DockSwitch..."
        DEVICES="$("${TMP_DIR}/DockSwitch" devices | sort -u)"
        echo "    USB devices attached now:"
        while read -r device; do echo "      ${device}"; done <<<"${DEVICES:-(none)}"
        echo "    Your enabled keyboard layouts:"
        "${TMP_DIR}/DockSwitch" layouts | sed 's/^/      /'
        echo ""

        DEVICE_NAME=""
        while [[ -z "${DEVICE_NAME// /}" ]]; do
            read -rp "Enter the USB device name to monitor (or part of it): " DEVICE_NAME </dev/tty
        done
        if ! grep -qiF -- "${DEVICE_NAME}" <<<"${DEVICES}"; then
            echo "    Note: '${DEVICE_NAME}' is not attached right now. That's fine if it is unplugged."
        fi

        LAYOUT_CONNECTED="$(ask_layout "Enter keyboard layout when connected")"
        SCROLL_CONNECTED="$(ask_scroll "Enter scroll direction when connected (natural/standard)")"
        LAYOUT_DISCONNECTED="$(ask_layout "Enter keyboard layout when disconnected")"
        SCROLL_DISCONNECTED="$(ask_scroll "Enter scroll direction when disconnected (natural/standard)")"
    fi

    echo ""
    echo "==> Creating directories..."
    mkdir -p "${HOME}/.local/bin"
    mkdir -p "${HOME}/.config/dockswitch"
    mkdir -p "${LOG_DIR}"
    mkdir -p "${HOME}/Library/LaunchAgents"

    echo "==> Installing binary..."
    launchctl bootout "gui/$(id -u)/${LABEL}" 2>/dev/null || true
    install -m 755 "${TMP_DIR}/DockSwitch" "${BINARY_DEST}"

    if [[ "${KEEP_CONFIG}" == false ]]; then
        echo "==> Writing config..."
        cat >"${CONFIG_DEST}" <<EOF
{
    "deviceName": "$(json_escape "${DEVICE_NAME}")",
    "onConnected": {
        "keyboardLayout": "${LAYOUT_CONNECTED}",
        "scrollDirection": "${SCROLL_CONNECTED}"
    },
    "onDisconnected": {
        "keyboardLayout": "${LAYOUT_DISCONNECTED}",
        "scrollDirection": "${SCROLL_DISCONNECTED}"
    }
}
EOF
    fi

    echo "==> Installing LaunchAgent..."
    sed "s|__HOME__|${HOME}|g" "${TMP_DIR}/com.dockswitch.plist.template" >"${PLIST_DEST}"

    echo "==> Loading LaunchAgent..."
    # launchd can still be finishing the bootout of an earlier version.
    for attempt in 1 2 3 4 5; do
        if launchctl bootstrap "gui/$(id -u)" "${PLIST_DEST}" 2>/dev/null; then break; fi
        if [[ "${attempt}" == 5 ]]; then
            echo "Could not start DockSwitch. Try: launchctl bootstrap gui/$(id -u) ${PLIST_DEST}"
            exit 1
        fi
        sleep 1
    done

    echo ""
    echo "dockswitch installed and running."
    echo "Edit config : ${CONFIG_DEST} (picked up when you save)"
    echo "View logs   : tail -f ${LOG_DIR}/stdout.log"

    if [[ "${REMOVE_XCODE}" == true ]]; then
        echo "==> Removing Xcode Command Line Tools..."
        sudo rm -rf /Library/Developer/CommandLineTools
        echo "    Xcode Command Line Tools removed."
    fi
}

main "$@"
