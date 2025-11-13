#!/usr/bin/env bash
# Levanta una sesión tmux con N instancias de redis-server (en modo cluster)
# y, al final, crea el cluster con redis-cli --cluster create.
#
# Uso:
#   ./start-cluster.sh -n 6           # crea 6 nodos en puertos 7000..7005, replicas=1 por defecto si n>=6
#   ./start-cluster.sh -n 3 -p 7100   # crea 3 nodos en 7100..7102
#   ./start-cluster.sh -n 6 -r 0 -s mi-sesion  # replicas=0, session name personalizada
#
set -euo pipefail

PATH=$PATH:/opt/homebrew/bin

usage() {
  cat <<EOF
Uso: $0 -n NODES [-p BASE_PORT] [-s SESSION] [-r REPLICAS] [--force] [--attach]
  -n NODES       Número de procesos/instancias Redis (obligatorio)
  -p BASE_PORT   Puerto base (por defecto 7000)
  -s SESSION     Nombre de la sesión tmux (por defecto redis-cluster)
  -r REPLICAS    Número de réplicas por maestro (por defecto: 1 si N>=6, else 0)
  --force        Si existe la sesión la mata antes de crear (útil para reinicios)
  --attach       Al final se adjunta automáticamente a la sesión tmux
EOF
  exit 1
}

# Defaults
BASE_PORT=7000
SESSION="redis-cluster"
FORCE=0
ATTACH=0
REPLICAS_SET=
NODES=

# Parse args (simple)
while [[ $# -gt 0 ]]; do
  case "$1" in
  -n)
    NODES="$2"
    shift 2
    ;;
  -p)
    BASE_PORT="$2"
    shift 2
    ;;
  -s)
    SESSION="$2"
    shift 2
    ;;
  -r)
    REPLICAS_SET="$2"
    shift 2
    ;;
  --force)
    FORCE=1
    shift
    ;;
  --attach)
    ATTACH=1
    shift
    ;;
  -h | --help) usage ;;
  *)
    echo "Parámetro desconocido: $1"
    usage
    ;;
  esac
done

if [[ -z "$NODES" ]]; then
  echo "ERROR: -n NODES es obligatorio."
  usage
fi

if ! command -v tmux >/dev/null 2>&1; then
  echo "ERROR: tmux no está instalado o no está en PATH."
  exit 2
fi

if ! command -v redis-server >/dev/null 2>&1; then
  echo "ERROR: redis-server no está instalado o no está en PATH."
  exit 2
fi

if ! command -v redis-cli >/dev/null 2>&1; then
  echo "ERROR: redis-cli no está instalado o no está en PATH."
  exit 2
fi

# Determine replicas default if not set
if [[ -z "$REPLICAS_SET" ]]; then
  if ((NODES >= 6)); then
    REPLICAS=1
  else
    REPLICAS=0
  fi
else
  REPLICAS="$REPLICAS_SET"
fi

# Prepare directories
BASE_DIR="$(pwd)/redis-cluster"
CONF_DIR="$BASE_DIR/conf"
DATA_DIR="$BASE_DIR/data"
LOG_DIR="$BASE_DIR/logs"

mkdir -p "$CONF_DIR" "$DATA_DIR" "$LOG_DIR"

# If session exists
if tmux has-session -t "$SESSION" 2>/dev/null; then
  if ((FORCE == 1)); then
    echo "Sesión tmux $SESSION ya existe. La eliminaré por --force..."
    tmux kill-session -t "$SESSION"
  else
    echo "ERROR: La sesión tmux $SESSION ya existe. Usa --force para reiniciar."
    exit 3
  fi
fi

# Create per-node config and start each server inside its own tmux window.
declare -a PORTS=()
for ((i = 0; i < NODES; i++)); do
  PORT=$((BASE_PORT + i))
  PORTS+=("$PORT")
  NODE_DATA="$DATA_DIR/$PORT"
  mkdir -p "$NODE_DATA"

  CONF_FILE="$CONF_DIR/redis-$PORT.conf"
  cat >"$CONF_FILE" <<EOF
bind 127.0.0.1
port $PORT
cluster-enabled yes
cluster-config-file nodes-$PORT.conf
cluster-node-timeout 5000
appendonly yes
dir $NODE_DATA
protected-mode no
daemonize no
logfile "$LOG_DIR/redis-$PORT.log"
EOF
done

# Start tmux session and windows
echo "Creando sesión tmux '$SESSION' y lanzando $NODES instancias (puertos ${PORTS[*]})..."
# Start the first window and command there
first_port=${PORTS[0]}
tmux new-session -d -s "$SESSION" -n "node-$first_port" "redis-server \"$CONF_DIR/redis-$first_port.conf\""

# Remaining windows
for ((idx = 1; idx < ${#PORTS[@]}; idx++)); do
  p=${PORTS[$idx]}
  tmux new-window -t "$SESSION" -n "node-$p" "redis-server \"$CONF_DIR/redis-$p.conf\""
done

# Give servers a moment to start
echo "Esperando 2 segundos para que los servidores inicien..."
sleep 2

# Verify servers are up (try ping)
echo "Comprobando que los servidores respondan..."
for port in "${PORTS[@]}"; do
  if ! redis-cli -p "$port" PING >/dev/null 2>&1; then
    echo "Aviso: redis en 127.0.0.1:$port no respondió PING. Revisa logs en $LOG_DIR."
  else
    echo "OK: 127.0.0.1:$port"
  fi
done

# Create cluster: build list of host:port
ADDRS=""
for p in "${PORTS[@]}"; do
  ADDRS="$ADDRS 127.0.0.1:$p"
done

# If replicas > 0, check that there's enough nodes (masters must be divisible by 3)
if ((REPLICAS > 0)); then
  # Redis cluster needs at least 3 masters; number of masters = NODES / (1 + REPLICAS)
  masters=$((NODES / (REPLICAS + 1)))
  if ((masters < 3)); then
    echo "ERROR: Con REPLICAS=$REPLICAS y NODES=$NODES no hay suficientes maestros (se requieren >=3)."
    echo "Reduce replicas o aumenta NODES."
    exit 4
  fi
fi

echo "Creando cluster con redis-cli --cluster create${ADDRS} --cluster-replicas $REPLICAS --cluster-yes"
# Run creation command inside the shell (not inside tmux)
redis-cli --cluster create ${ADDRS} --cluster-replicas "$REPLICAS" --cluster-yes

echo "Cluster creado. Archivos de configuración: $CONF_DIR, datos: $DATA_DIR, logs: $LOG_DIR"
echo "Para ver la sesión tmux y las ventanas ejecuta: tmux attach -t $SESSION"
if ((ATTACH == 1)); then
  tmux attach -t "$SESSION"
fi

exit 0
