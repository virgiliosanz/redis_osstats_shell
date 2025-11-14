#!/usr/bin/env bash
# Start a tmux session that launches a Redis sentinel setup:
#  - 1 master Redis
#  - 2 replica Redis
#  - 3 sentinel instances monitoring the master
# Each instance uses a per-instance config and writes a pidfile under WORKDIR.
#
# Usage:
#   ./start-tmux-redis-sentinel.sh [-s <session>] [-w <workdir>] [-p <base_port>]
#
set -euo pipefail

SESSION="redis-sentinel"
WORKDIR="$(pwd)/redis-sentinel-data"
BASE_PORT=6379           # master at BASE_PORT, slaves at BASE_PORT+1 and +2
SENTINEL_BASE_OFFSET=100 # sentinels will run at BASE_PORT + SENTINEL_BASE_OFFSET + {0,1,2}
MASTER_NAME="mymaster"
NUM_SENTINELS=3

print_usage() {
  cat <<USAGE
Start a tmux session with 1 master, 2 replicas and 3 sentinels.

Usage:
  $0 [-s <session>] [-w <workdir>] [-p <base_port>] [-h]

Options:
  -s  tmux session name (default: ${SESSION})
  -w  working directory for configs/logs/pids (default: ${WORKDIR})
  -p  base port for master (replicas use base+1, base+2). Default: ${BASE_PORT}
  -h  show this help and exit

Requirements:
  - tmux, redis-server, redis-sentinel, redis-cli in PATH.

Notes:
  - All instances bind to 127.0.0.1 and are meant for local testing.
  - This script writes pidfiles under WORKDIR and waits for them to appear.
USAGE
}

while getopts ":s:w:p:h" opt; do
  case ${opt} in
  s) SESSION="${OPTARG}" ;;
  w) WORKDIR="${OPTARG}" ;;
  p) BASE_PORT="${OPTARG}" ;;
  h)
    print_usage
    exit 0
    ;;
  \?)
    echo "Invalid option -${OPTARG}" >&2
    print_usage
    exit 1
    ;;
  :)
    echo "Option -${OPTARG} requires an argument." >&2
    print_usage
    exit 1
    ;;
  esac
done

command -v tmux >/dev/null 2>&1 || {
  echo "tmux not found in PATH"
  exit 1
}
command -v redis-server >/dev/null 2>&1 || {
  echo "redis-server not found in PATH"
  exit 1
}
command -v redis-cli >/dev/null 2>&1 || {
  echo "redis-cli not found in PATH"
  exit 1
}

if tmux has-session -t "${SESSION}" 2>/dev/null; then
  echo "tmux session '${SESSION}' already exists. Kill it first or choose another name."
  exit 1
fi

mkdir -p "${WORKDIR}"

MASTER_PORT=$((BASE_PORT))
SLAVE1_PORT=$((BASE_PORT + 1))
SLAVE2_PORT=$((BASE_PORT + 2))
SENTINEL_PORTS=()
for i in $(seq 0 $((NUM_SENTINELS - 1))); do
  SENTINEL_PORTS+=($((BASE_PORT + SENTINEL_BASE_OFFSET + i)))
done

echo "Will create:"
echo "  master:   127.0.0.1:${MASTER_PORT} (name: ${MASTER_NAME})"
echo "  replicas: 127.0.0.1:${SLAVE1_PORT}, 127.0.0.1:${SLAVE2_PORT}"
echo "  sentinels:${SENTINEL_PORTS[*]}"
echo "  workdir:  ${WORKDIR}"
echo

# Helper to write redis conf (master or replica)
write_redis_conf() {
  local role="$1" # master | slave
  local port="$2"
  local conf="${WORKDIR}/redis-${port}.conf"
  local logfile="${WORKDIR}/redis-${port}.log"
  local pidfile="${WORKDIR}/redis-${port}.pid"
  cat >"${conf}" <<EOF
bind 127.0.0.1
port ${port}
protected-mode no
daemonize no
dir ${WORKDIR}
logfile ${logfile}
pidfile ${pidfile}
appendonly yes
EOF
  if [ "${role}" = "slave" ]; then
    echo "replicaof 127.0.0.1 ${MASTER_PORT}" >>"${conf}"
  fi
  echo "${conf}"
}

# Helper to write sentinel conf
write_sentinel_conf() {
  local port="$1"
  local conf="${WORKDIR}/sentinel-${port}.conf"
  local logfile="${WORKDIR}/sentinel-${port}.log"
  local pidfile="${WORKDIR}/sentinel-${port}.pid"
  cat >"${conf}" <<EOF
port ${port}
dir ${WORKDIR}
pidfile ${pidfile}
logfile ${logfile}
protected-mode no

# Monitor the master (name, ip, port, quorum)
sentinel monitor ${MASTER_NAME} 127.0.0.1 ${MASTER_PORT} 2
# how long before a master is considered down (ms)
sentinel down-after-milliseconds ${MASTER_NAME} 5000
# how long to wait during failover (ms)
sentinel failover-timeout ${MASTER_NAME} 10000
# how many replicas to reconfigure at once
sentinel parallel-syncs ${MASTER_NAME} 1
EOF
  echo "${conf}"
}

echo "Writing configs..."
master_conf=$(write_redis_conf "master" "${MASTER_PORT}")
slave1_conf=$(write_redis_conf "slave" "${SLAVE1_PORT}")
slave2_conf=$(write_redis_conf "slave" "${SLAVE2_PORT}")

sentinel_confs=()
for p in "${SENTINEL_PORTS[@]}"; do
  sentinel_confs+=("$(write_sentinel_conf "${p}")")
done

echo "Starting tmux session '${SESSION}' and processes..."
tmux new-session -d -s "${SESSION}" -n "redis-${MASTER_PORT}"

# Start master in first window
tmux send-keys -t "${SESSION}" "redis-server \"${master_conf}\"" C-m
echo "  master started on ${MASTER_PORT} (conf: ${master_conf})"

# Start slave1 and slave2 in new windows
tmux new-window -t "${SESSION}" -n "redis-${SLAVE1_PORT}" "bash -lc 'redis-server \"${slave1_conf}\"'"
echo "  replica started on ${SLAVE1_PORT} (conf: ${slave1_conf})"
tmux new-window -t "${SESSION}" -n "redis-${SLAVE2_PORT}" "bash -lc 'redis-server \"${slave2_conf}\"'"
echo "  replica started on ${SLAVE2_PORT} (conf: ${slave2_conf})"

# Start sentinels in separate windows
for idx in "${!SENTINEL_PORTS[@]}"; do
  p=${SENTINEL_PORTS[$idx]}
  conf="${sentinel_confs[$idx]}"
  tmux new-window -t "${SESSION}" -n "sentinel-${p}" "bash -lc 'redis-sentinel \"${conf}\"'"
  echo "  sentinel started on ${p} (conf: ${conf})"
done

echo
echo "Waiting for pidfiles to appear (up to 10s)..."
# Wait for pidfiles for each instance (timeout)
wait_for_pidfile() {
  local pidfile="$1"
  local attempts=0
  while [ ! -f "${pidfile}" ] && [ ${attempts} -lt 10 ]; do
    attempts=$((attempts + 1))
    sleep 1
  done
  if [ -f "${pidfile}" ]; then
    echo "  found pidfile: ${pidfile}"
    return 0
  else
    echo "  timeout waiting for pidfile: ${pidfile}"
    return 1
  fi
}

# Collect expected pidfiles
expected_pidfiles=("${WORKDIR}/redis-${MASTER_PORT}.pid" "${WORKDIR}/redis-${SLAVE1_PORT}.pid" "${WORKDIR}/redis-${SLAVE2_PORT}.pid")
for p in "${SENTINEL_PORTS[@]}"; do
  expected_pidfiles+=("${WORKDIR}/sentinel-${p}.pid")
done

for pf in "${expected_pidfiles[@]}"; do
  wait_for_pidfile "${pf}" || true
done

echo
echo "Verifying pidfiles and processes..."
for pf in "${expected_pidfiles[@]}"; do
  if [ -f "${pf}" ]; then
    pid=$(cat "${pf}" 2>/dev/null || true)
    if [ -n "${pid}" ] && kill -0 "${pid}" 2>/dev/null; then
      echo "  pid ${pid} from ${pf} is running."
    else
      echo "  pidfile ${pf} exists but process not running or pid invalid."
    fi
  else
    echo "  pidfile ${pf} missing (process may not have started correctly)."
  fi
done

echo
echo "Setup complete. Attach to tmux session with:"
echo "  tmux attach -t ${SESSION}"
echo
echo "To stop and cleanup run the stop script (stop-tmux-redis-sentinel.sh)."
