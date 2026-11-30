#!/usr/bin/env bash
set -euo pipefail

# Group-writable output files (0664) and directories (0775)
umask 0002

PUID="${PUID:-1000}"
PGID="${PGID:-1000}"
CACHE_DIR="${CACHE_DIR:-/cache}"

export HOME="${CACHE_DIR}"
export HF_HOME="${CACHE_DIR}/huggingface"

# If container was already started as a non-root user (--user), exec directly
if [ "$(id -u)" -ne 0 ]; then
    mkdir -p "${CACHE_DIR}" 2>/dev/null || true
    exec "$@"
fi

# Ensure cache directory exists and is writable by target UID:GID
mkdir -p "${CACHE_DIR}"
chown "${PUID}:${PGID}" "${CACHE_DIR}" 2>/dev/null || true

if [ "${PUID}" = "0" ] && [ "${PGID}" = "0" ]; then
    exec "$@"
fi

exec setpriv --reuid="${PUID}" --regid="${PGID}" --clear-groups -- "$@"
