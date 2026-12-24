#!/usr/bin/env bash
# Install dev.ac.anemokeyd as a root LaunchDaemon using a verified root-only ancestor chain.
# Must be run manually by the user with sudo (or with --uid <uid> from a root shell).
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "error: run with sudo: sudo $0" >&2
  exit 1
fi

TARGET_UID="${SUDO_UID:-}"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --uid)
      if [[ $# -lt 2 ]]; then
        echo "usage: sudo $0 [--uid <uid>]" >&2
        exit 1
      fi
      TARGET_UID="$2"
      shift 2
      ;;
    *)
      echo "usage: sudo $0 [--uid <uid>]" >&2
      exit 1
      ;;
  esac
done

TMP_BIN=""
TMP_PLIST=""
trap 'rm -f ${TMP_BIN:+"${TMP_BIN}"} ${TMP_PLIST:+"${TMP_PLIST}"}' EXIT

if ! [[ "${TARGET_UID}" =~ ^[0-9]+$ ]] || [[ "${TARGET_UID}" -le 0 ]]; then
  echo "error: non-zero user uid required (run via sudo from your user account, or pass --uid <uid>)" >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
SRC_BIN="${REPO_DIR}/build/anemokeyd"
DEST_DIR="/Library/PrivilegedHelperTools"
DEST_BIN="${DEST_DIR}/dev.ac.anemokeyd"
PLIST_DIR="/Library/LaunchDaemons"
PLIST_PATH="${PLIST_DIR}/dev.ac.anemokeyd.plist"
LABEL="dev.ac.anemokeyd"

if [[ ! -x "${SRC_BIN}" ]]; then
  echo "error: ${SRC_BIN} not found; run 'make daemon' first" >&2
  exit 1
fi

# Assert directory exists, is not a symlink, is owned by root:wheel, and is not group/world writable.
assert_root_dir() {
  local d="$1"
  if [[ -L "$d" || ! -d "$d" ]]; then
    echo "error: ${d} is missing or is a symlink" >&2
    exit 1
  fi
  local info uid gid mode
  info="$(stat -f '%u %g %Op' "$d")"
  read -r uid gid mode <<< "${info}"
  local perms="${mode: -3}"
  local g_w=$(( (8#${perms:1:1} & 2) ))
  local o_w=$(( (8#${perms:2:1} & 2) ))
  if [[ "${uid}" -ne 0 || "${gid}" -ne 0 || "${g_w}" -ne 0 || "${o_w}" -ne 0 ]]; then
    echo "error: unsafe directory ownership/mode on ${d}: uid=${uid} gid=${gid} mode=${mode}" >&2
    exit 1
  fi
}

# Verify ancestors BEFORE creating subdirectories.
for d in "/" "/Library"; do
  assert_root_dir "$d"
done

for d in "${DEST_DIR}" "${PLIST_DIR}"; do
  if [[ -L "$d" ]]; then
    echo "error: ${d} is a symlink" >&2
    exit 1
  fi
  if [[ ! -e "$d" ]]; then
    mkdir -m 0755 "$d"
    chown root:wheel "$d"
  fi
  assert_root_dir "$d"
done

# Unload any existing daemon and wait briefly for launchd teardown before bootstrapping.
if launchctl print "system/${LABEL}" >/dev/null 2>&1; then
  launchctl bootout "system/${LABEL}" 2>/dev/null || true
  for _ in $(seq 1 20); do
    if ! launchctl print "system/${LABEL}" >/dev/null 2>&1; then
      break
    fi
    sleep 0.1
  done
fi

# Atomic new-inode install + ad-hoc sign (avoids in-place Mach-O signature invalidation).
TMP_BIN="${DEST_BIN}.tmp.$$"
install -o root -g wheel -m 0755 "${SRC_BIN}" "${TMP_BIN}"
codesign --force --sign - "${TMP_BIN}" >/dev/null
mv -f "${TMP_BIN}" "${DEST_BIN}"

TMP_PLIST="${PLIST_PATH}.tmp.$$"
cat > "${TMP_PLIST}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${LABEL}</string>
    <key>ProgramArguments</key>
    <array>
        <string>${DEST_BIN}</string>
        <string>--uid</string>
        <string>${TARGET_UID}</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>StandardErrorPath</key>
    <string>/dev/null</string>
</dict>
</plist>
EOF
chown root:wheel "${TMP_PLIST}"
chmod 0644 "${TMP_PLIST}"
mv -f "${TMP_PLIST}" "${PLIST_PATH}"

launchctl bootstrap system "${PLIST_PATH}"
echo "Installed and started ${LABEL} for uid ${TARGET_UID}."
echo "Socket: /var/run/dev.ac.anemokeyd/sock"
