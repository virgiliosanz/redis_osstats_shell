#!/usr/bin/env bash
# Stop the tmux session and Redis/Sentinel processes started by the start script,
# using pidfiles under WORKDIR as the primary method, and remove WORKDIR afterwards.
#
# This script defaults to removing WORKDIR after shutting down processes,
# because you requested the stop script to leave the system clean.
#
# Usage:
#   ./stop-tmux-redis-sentinel.sh [-s <session>] [-w <workdir>] [-p <base_port>] [-h]
#
set -euo pipefail

SESSION="redis-sentinel"
WORKDIR="$(pwd)/redis-sentinel-data"
BASE_PORT=6379
SENTINEL_BASE_OFFSET=100
NUM_SENTINELS=3
# Default to remove data directory to "leave everything clean"
REMOVE_DATA=1

print_usage() {
  cat <<USAGE
Stop the tmux session and Redis/Sentinel instances, prefer pidfiles, then remove workdir.

Usage:
  $0 [-s <session>] [-w <workdir>] [-p <base_port>] [--keep-data] [-h]

Options:
  -s  tmux session name (default: ${SESSION})
  -w  working directory used by start script (default: ${WORKDIR})
  -p  base port used by start script (default: ${BASE_PORT})
  --keep-data  keep the working directory instead of removing it
  -h  show this help and exit
USAGE
}

while [ $# -gt 0 ]; do
  case "$1" in
    -s) SESSION="$2"; shift 2 ;;
    -w) WORKDIR="$2"; shift 2 ;;
    -p) BASE_PORT="$2"; shift 2 ;;
    --keep-data) REMOVE_DATA=0; shift ;;
    -h) print_usage; exit 0 ;;
    *) echo "Unknown arg: $1"; print_usage; exit 1 ;;
  esac
done

MASTER_PORT=$((BASE_PORT))
SLAVE1_PORT=$((BASE_PORT + 1))
SLAVE2_PORT=$((BASE_PORT + 2))
SENTINEL_PORTS=()
for i in $(seq 0 $((NUM_SENTINELS - 1))); do
  SENTINEL_PORTS+=($((BASE_PORT + SENTINEL_BASE_OFFSET + i)))
done

echo "Stop script settings:"
echo "  session:    ${SESSION}"
echo "  workdir:    ${WORKDIR}"
echo "  base_port:  ${BASE_PORT}"
echo "  master:      ${MASTER_PORT}"
echo "  replicas:    ${SLAVE1_PORT}, ${SLAVE2_PORT}"
echo "  sentinels:   ${SENTINEL_PORTS[*]}"
echo "  remove_data: ${REMOVE_DATA}"
echo

# 1) Kill tmux session first to avoid respawning
if command -v tmux >/dev/null 2>&1; then
  if tmux has-session -t "${SESSION}" 2>/dev/null; then
    echo "Killing tmux session '${SESSION}'..."
    tmux kill-session -t "${SESSION}" || true
    echo "tmux session killed."
  else
    echo "tmux session '${SESSION}' does not exist."
  fi
else
  echo "tmux not present; skipping tmux kill."
fi

# 2) Try graceful shutdown using redis-cli for known redis and sentinel ports
if command -v redis-cli >/dev/null 2>&1; then
  echo
  echo "Attempting graceful shutdown via redis-cli for Redis instances..."
  for p in ${MASTER_PORT} ${SLAVE1_PORT} ${SLAVE2_PORT}; do
    if redis-cli -h 127.0.0.1 -p "${p}" ping >/dev/null 2>&1; then
      echo "  sending SHUTDOWN to 127.0.0.1:${p} ..."
      set +e
      redis-cli -h 127.0.0.1 -p "${p}" shutdown >/dev/null 2>&1 || true
      set -e
    else
      echo "  no redis at 127.0.0.1:${p} (skip)"
    fi
  done

  echo
  echo "Attempting graceful shutdown via redis-cli for Sentinels..."
  for p in "${SENTINEL_PORTS[@]}"; do
    if redis-cli -p "${p}" ping >/dev/null 2>&1; then
      echo "  sending SHUTDOWN to sentinel ${p} ..."
      set +e
      redis-cli -p "${p}" shutdown >/dev/null 2>&1 || true
      set -e
    else
      echo "  no sentinel at ${p} (skip)"
    fi
  done
else
  echo "redis-cli not found; skipping graceful shutdown step."
fi

# small wait for processes to exit on their own
sleep 1

# Helper: kill pids gracefully (TERM then wait then KILL)
kill_pids_graceful() {
  local pids=("$@")
  [ ${#pids[@]} -gt 0 ] || return
  echo "Sending SIGTERM to PIDs: ${pids[*]}"
  for pid in "${pids[@]}"; do
    if kill -0 "${pid}" 2>/dev/null; then
      kill "${pid}" || true
    fi
  done

  # wait up to 5s
  for i in {1..5}; do
    sleep 1
    remaining=()
    for pid in "${pids[@]}"; do
      if kill -0 "${pid}" 2>/dev/null; then
        remaining+=("${pid}")
      fi
    done
    [ ${#remaining[@]} -eq 0 ] && { echo "All PIDs exited after SIGTERM."; return; }
    echo "Waiting for PIDs to exit: ${remaining[*]}"
  done

  # force kill remaining
  still_alive=()
  for pid in "${pids[@]}"; do
    if kill -0 "${pid}" 2>/dev/null; then
      still_alive+=("${pid}")
    fi
  done
  if [ ${#still_alive[@]} -gt 0 ]; then
    echo "Sending SIGKILL to: ${still_alive[*]}"
    for pid in "${still_alive[@]}"; do
      kill -9 "${pid}" || true
    done
  fi
}

# 3) Stop processes via pidfiles (preferred)
PIDS_TO_KILL=()
if [ -d "${WORKDIR}" ]; then
  for p in ${MASTER_PORT} ${SLAVE1_PORT} ${SLAVE2_PORT}; do
    pf="${WORKDIR}/redis-${p}.pid"
    if [ -f "${pf}" ]; then
      pid=$(cat "${pf}" 2>/dev/null || true)
      if [ -n "${pid}" ] && kill -0 "${pid}" 2>/dev/null; then
        PIDS_TO_KILL+=("${pid}")
      else
        echo "Pidfile ${pf} exists but pid ${pid} not running."
      fi
    fi
  done

  for p in "${SENTINEL_PORTS[@]}"; do
    pf="${WORKDIR}/sentinel-${p}.pid"
    if [ -f "${pf}" ]; then
      pid=$(cat "${pf}" 2>/dev/null || true)
      if [ -n "${pid}" ] && kill -0 "${pid}" 2>/dev/null; then
        PIDS_TO_KILL+=("${pid}")
      else
        echo "Pidfile ${pf} exists but pid ${pid} not running."
      fi
    fi
  done
fi

# 4) If pidfiles yielded nothing, fall back to searching by listening ports (lsof/ss/fuser) then cmdline
if [ ${#PIDS_TO_KILL[@]} -eq 0 ]; then
  echo "No running PIDs found from pidfiles; falling back to port-based detection..."
  for p in ${MASTER_PORT} ${SLAVE1_PORT} ${SLAVE2_PORT} "${SENTINEL_PORTS[@]}"; do
    # try lsof
    if command -v lsof >/dev/null 2>&1; then
      for pid in $(lsof -ti tcp:"${p}" 2>/dev/null || true); do
        PIDS_TO_KILL+=("${pid}")
      done
    fi
    # try ss (collect pid)
    if command -v ss >/dev/null 2>&1 && [ ${#PIDS_TO_KILL[@]} -eq 0 ]; then
      for pid in $(ss -ltnp 2>/dev/null | awk -v port=":${p}" '$4 ~ port { if ($6 ~ /pid=/) { sub(/.*pid=/,"",$6); sub(/,.*/,"",$6); print $6 } }'); do
        PIDS_TO_KILL+=("${pid}")
      done
    fi
    # try fuser
    if command -v fuser >/dev/null 2>&1 && [ ${#PIDS_TO_KILL[@]} -eq 0 ]; then
      for pid in $(fuser -n tcp "${p}" 2>/dev/null || true); do
        PIDS_TO_KILL+=("${pid}")
      done
    fi
  done
fi

# 5) Last fallback: cmdline search for WORKDIR or config filenames
if [ ${#PIDS_TO_KILL[@]} -eq 0 ] && [ -n "${WORKDIR}" ]; then
  echo "Falling back to cmdline search for processes referencing ${WORKDIR}..."
  while IFS= read -r line; do
    pid=$(awk '{print $1}' <<<"${line}")
    cmd=$(awk '{$1=""; sub(/^ /,""); print}' <<<"${line}")
    if [[ "${cmd}" == *"${WORKDIR}"* ]]; then
      PIDS_TO_KILL+=("${pid}")
    fi
  done < <(ps -eo pid=,cmd= | grep -E '[r]edis-server|[r]edis-sentinel' || true)
fi

# Deduplicate PIDs
if [ ${#PIDS_TO_KILL[@]} -gt 0 ]; then
  IFS=$'\n' uniq_pids=($(printf "%s\n" "${PIDS_TO_KILL[@]}" | sort -u))
  PIDS_TO_KILL=("${uniq_pids[@]}")
  echo "PIDs detected to stop: ${PIDS_TO_KILL[*]}"
  kill_pids_graceful "${PIDS_TO_KILL[@]}"
else
  echo "No related redis/sentinel PIDs detected."
fi

# Safety net: pkill -f config basenames under workdir
if [ -d "${WORKDIR}" ]; then
  echo "Running safety pkill for config basenames (best-effort)..."
  for conf in "${WORKDIR}"/redis-*.conf "${WORKDIR}"/sentinel-*.conf; do
    [ -e "${conf}" ] || continue
    name=$(basename "${conf}")
    pkill -f "${name}" || true
  done
fi

# Final check
echo
echo "Final check for remaining redis/sentinel processes related to ${WORKDIR}:"
ps -eo pid=,cmd= | grep -E '[r]edis-server|[r]edis-sentinel' | grep -F "${WORKDIR}" || echo "  none found."

# Remove workdir if user wanted (default: yes)
if [ "${REMOVE_DATA}" -eq 1 ]; then
  if [ -d "${WORKDIR}" ]; then
    # heuristic: only remove if it contains expected files
    if ls "${WORKDIR}"/redis-*.pid >/dev/null 2>&1 || ls "${WORKDIR}"/sentinel-*.pid >/dev/null 2>&1 || ls "${WORKDIR}"/redis-*.conf >/dev/null 2>&1; then
      echo
      echo "Removing working directory ${WORKDIR} ..."
      rm -rf "${WORKDIR}"
      echo "Removed ${WORKDIR}."
    else
      echo
      echo "Directory ${WORKDIR} exists but does not contain expected sentinel/redis files; skipping removal to avoid accidental deletes."
    fi
  else
    echo "Working directory ${WORKDIR} does not exist."
  fi
else
  echo "Keeping working directory ${WORKDIR} as requested."
fi

echo
echo "Stop script finished."
