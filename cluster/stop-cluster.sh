#!/usr/bin/env bash
# Stop and clean up the tmux session and any redis-server processes started
# by start-tmux-redis-cluster.sh, and remove cluster data directories.
#
# This version will also detect and remove a directory named "redis-cluster"
# (if it looks like the cluster data directory created by the start script).
#
# Usage:
#   ./stop-tmux-redis-cluster.sh [-s <session_name>] [-w <workdir>]
#                                [-p <base_port>] [-n <nodes>]
#                                [--remove-data] [-h]
#
# Example (remove data directories):
#   ./stop-tmux-redis-cluster.sh -s redis-cluster -w ./redis-cluster-data -p 7000 -n 6 --remove-data
set -o errexit
set -o nounset
set -o pipefail

SESSION="redis-cluster"
WORKDIR="$(pwd)/redis-cluster-data"
BASE_PORT=7000
NODES=6
REMOVE_DATA=0

print_usage() {
  cat <<USAGE
Stop the tmux session and redis-server instances created for the Redis cluster.

Usage:
  $0 [-s <session_name>] [-w <workdir>] [-p <base_port>] [-n <nodes>] [--remove-data] [-h]

Options:
  -s  tmux session name to kill. Default: ${SESSION}
  -w  Working directory used for redis configs/logs. Default: ${WORKDIR}
  -p  Base port used when starting the cluster. Default: ${BASE_PORT}
  -n  Number of nodes started. Default: ${NODES}
  --remove-data  Remove the working directory after killing processes.
  -h  Show this help and exit.
USAGE
}

# Parse args
while [ $# -gt 0 ]; do
  case "$1" in
    -s) SESSION="$2"; shift 2 ;;
    -w) WORKDIR="$2"; shift 2 ;;
    -p) BASE_PORT="$2"; shift 2 ;;
    -n) NODES="$2"; shift 2 ;;
    --remove-data) REMOVE_DATA=1; shift ;;
    -h) print_usage; exit 0 ;;
    *) echo "Unknown arg: $1"; print_usage; exit 1 ;;
  esac
done

echo "Stop script settings:"
echo "  session:    ${SESSION}"
echo "  workdir:    ${WORKDIR}"
echo "  base_port:  ${BASE_PORT}"
echo "  nodes:      ${NODES}"
echo "  remove_data:${REMOVE_DATA}"
echo

# Kill tmux session first (if exists)
if command -v tmux >/dev/null 2>&1; then
  if tmux has-session -t "${SESSION}" 2>/dev/null; then
    echo "Killing tmux session '${SESSION}'..."
    tmux kill-session -t "${SESSION}" || true
    echo "tmux session '${SESSION}' killed."
  else
    echo "tmux session '${SESSION}' does not exist."
  fi
else
  echo "tmux not found in PATH; skipping tmux kill."
fi

# Attempt graceful shutdown via redis-cli on each port
if command -v redis-cli >/dev/null 2>&1; then
  echo
  echo "Attempting graceful shutdown with redis-cli for each expected port..."
  for i in $(seq 0 $((NODES - 1))); do
    port=$((BASE_PORT + i))
    if redis-cli -h 127.0.0.1 -p "${port}" ping >/dev/null 2>&1; then
      echo "  shutting down redis on port ${port}..."
      set +e
      redis-cli -h 127.0.0.1 -p "${port}" shutdown >/dev/null 2>&1
      rc=$?
      set -e
      if [ "${rc}" -eq 0 ]; then
        echo "    shutdown sent to ${port}."
      else
        echo "    redis-cli shutdown failed for ${port} (rc=${rc}). Will attempt to kill process."
      fi
    else
      echo "  no redis responding on port ${port} (skipping redis-cli shutdown)."
    fi
  done
else
  echo "redis-cli not found in PATH; skipping graceful shutdown step."
fi

# Wait a moment for graceful shutdown to take effect
sleep 1

# Collect remaining redis-server PIDs related to this workdir or to redis-*.conf files inside it
echo
echo "Looking for remaining redis-server processes related to ${WORKDIR}..."

PIDS_TO_KILL=()

while IFS= read -r line; do
  pid=$(awk '{print $1}' <<<"${line}")
  cmd=$(awk '{$1=""; sub(/^ /,""); print}' <<<"${line}")

  if [ -n "${WORKDIR}" ] && [[ "${cmd}" == *"${WORKDIR}"* ]]; then
    PIDS_TO_KILL+=("${pid}")
    continue
  fi

  for i in $(seq 0 $((NODES - 1))); do
    port=$((BASE_PORT + i))
    conf_name="redis-${port}.conf"
    if [[ "${cmd}" == *"${conf_name}"* ]]; then
      PIDS_TO_KILL+=("${pid}")
      break
    fi
  done
done < <(ps -eo pid=,cmd= | grep '[r]edis-server' || true)

# Deduplicate PIDs
if [ ${#PIDS_TO_KILL[@]} -gt 0 ]; then
  IFS=$'\n' uniq_pids=($(printf "%s\n" "${PIDS_TO_KILL[@]}" | sort -u))
  echo "Found redis-server PIDs to terminate: ${uniq_pids[*]}"
else
  echo "No redis-server processes found that match the working directory or configs."
  uniq_pids=()
fi

# Terminate found processes: TERM -> wait -> KILL if necessary
if [ ${#uniq_pids[@]} -gt 0 ]; then
  echo
  echo "Sending SIGTERM to processes..."
  for pid in "${uniq_pids[@]}"; do
    if kill -0 "${pid}" 2>/dev/null; then
      kill "${pid}" || true
      echo "  SIGTERM -> ${pid}"
    else
      echo "  PID ${pid} no longer exists."
    fi
  done

  for i in {1..5}; do
    sleep 1
    still_alive=()
    for pid in "${uniq_pids[@]}"; do
      if kill -0 "${pid}" 2>/dev/null; then
        still_alive+=("${pid}")
      fi
    done
    if [ ${#still_alive[@]} -eq 0 ]; then
      echo "All redis-server processes exited after SIGTERM."
      break
    else
      echo "Waiting for PIDs to exit: ${still_alive[*]}"
    fi
  done

  remaining=()
  for pid in "${uniq_pids[@]}"; do
    if kill -0 "${pid}" 2>/dev/null; then
      remaining+=("${pid}")
    fi
  done

  if [ ${#remaining[@]} -gt 0 ]; then
    echo "Sending SIGKILL to remaining PIDs: ${remaining[*]}"
    for pid in "${remaining[@]}"; do
      kill -9 "${pid}" || true
      echo "  SIGKILL -> ${pid}"
    done
  fi
fi

# As an extra safety-net: pkill -f against config filenames in the workdir
if [ -d "${WORKDIR}" ]; then
  if ls "${WORKDIR}"/redis-*.conf >/dev/null 2>&1; then
    echo
    echo "As a safety measure, pkill -f against config filenames in ${WORKDIR}..."
    for conf in "${WORKDIR}"/redis-*.conf; do
      name=$(basename "${conf}")
      pkill -f "${name}" || true
    done
  fi
fi

# Final check: list any redis-server processes still running and related to the workdir
echo
echo "Final check for redis-server processes related to ${WORKDIR}:"
ps -eo pid=,cmd= | grep '[r]edis-server' | grep -F "${WORKDIR}" || echo "  none found."

# --- Removal of data directories ---

# Helper to remove a directory if it exists and looks like a redis cluster data dir
remove_if_cluster_dir() {
  dirpath="$1"
  if [ -d "${dirpath}" ]; then
    # Heuristic: check for expected config or nodes files inside
    if ls "${dirpath}"/redis-*.conf >/dev/null 2>&1 || ls "${dirpath}"/nodes-*.conf >/dev/null 2>&1 || ls "${dirpath}"/redis-*.log >/dev/null 2>&1; then
      echo
      echo "Removing detected cluster directory: ${dirpath}"
      rm -rf "${dirpath}"
      echo "Removed ${dirpath}."
      return 0
    else
      echo
      echo "Directory ${dirpath} exists but does not contain obvious redis cluster files; skipping removal."
      return 1
    fi
  else
    return 2
  fi
}

# If user requested removal, remove the declared WORKDIR
if [ "${REMOVE_DATA}" -eq 1 ]; then
  remove_if_cluster_dir "${WORKDIR}" || true
fi

# Additionally: check for a directory named "redis-cluster" in current working directory
ALT_DIR="$(pwd)/redis-cluster"
# The user asked to remove the 'redis-cluster' directory created by start script;
# we'll remove it if it looks like the cluster data directory (heuristic above).
if [ -d "${ALT_DIR}" ]; then
  echo
  echo "Detected '${ALT_DIR}'. Checking contents..."
  remove_if_cluster_dir "${ALT_DIR}" || true
fi

echo
echo "Stop script finished."
