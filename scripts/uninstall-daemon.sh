#!/usr/bin/env bash
# Cleanly unload dev.ac.anemokeyd (which restores auto fans & uncapped GPU) and remove files.
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "error: run with sudo: sudo $0" >&2
  exit 1
fi

LABEL="dev.ac.anemokeyd"
if launchctl print "system/${LABEL}" >/dev/null 2>&1; then
  launchctl bootout "system/${LABEL}" 2>/dev/null || true
  for _ in $(seq 1 20); do
    if ! launchctl print "system/${LABEL}" >/dev/null 2>&1; then
      break
    fi
    sleep 0.1
  done
fi
rm -f /Library/LaunchDaemons/dev.ac.anemokeyd.plist
rm -f /Library/PrivilegedHelperTools/dev.ac.anemokeyd
if ! pgrep -x anemokeyd >/dev/null 2>&1; then
  rm -f /var/run/dev.ac.anemokeyd/sock /var/run/dev.ac.anemokeyd/lock /var/run/dev.ac.anemokeyd.sock
  rmdir /var/run/dev.ac.anemokeyd 2>/dev/null || true
fi
echo "Removed ${LABEL} and restored automatic thermal control."
