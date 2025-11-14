#!/bin/bash

# =================================================================
# REDIS ADVANCED SIZING SCRIPT (BASH) - V3.3 (Sentinel Fix)
# Fix: Robust Master Name extraction in Sentinel mode.
# =================================================================

# --- Usage:
# REDIS_HOST=192.168.1.23 REDIS_PORT=6379 OUTPUT_FILE="mydb.txt" ./osstats.sh
# REDIS_HOST=192.168.1.25 REDIS_PORT=6380 REDIS_AUTH_PARAMS="-a password" OUTPUT_FILE="mydb2.txt" ./osstats.sh

# --- 0. CONNECTION CONFIGURATION (ADJUST AS NEEDED) ---
DEFAULT_REDIS_HOST="127.0.0.1"
DEFAULT_REDIS_PORT="6379"
DEFAULT_REDIS_AUTH_PARAMS=""
# REDIS_AUTH_PARAMS="-a your_password"

# Use database name...
DEFAULT_OUTPUT_FILE="redis_sizing_report_$(date +%Y%m%d).txt"

# Check config from environment params
REDIS_HOST=${REDIS_HOST:-$DEFAULT_REDIS_HOST}
REDIS_PORT=${REDIS_PORT:-$DEFAULT_REDIS_PORT}
REDIS_AUTH_PARAMS=${REDIS_AUTH_PARAMS:-$DEFAULT_REDIS_AUTH_PARAMS}
OUTPUT_FILE=${OUTPUT_FILE:-$DEFAULT_OUTPUT_FILE}

# =================================================================
# 0. Helper functions
# =================================================================
log() {
    echo "$@" | tee -a "$OUTPUT_FILE"
}

redis_cli() {
    redis-cli -h "$REDIS_HOST" -p "$REDIS_PORT" $REDIS_AUTH_PARAMS $@ 2>/dev/null
}

# =================================================================
# 1. DEPENDENCY AND CONNECTION CHECK
# =================================================================
NODES_TO_SCAN=() # Array of data nodes to inspect

# Check 1: Is redis-cli installed?
if ! command -v redis-cli &>/dev/null; then
    log "!!! ERROR: The 'redis-cli' command was not found. !!!"
    log "!!! Please ensure the Redis Command Line Interface is installed and available in the system PATH. !!!"
    exit 1
fi

# Check 2: Is the connection successful?
log "[CHECK] Attempting initial connection to $REDIS_HOST:$REDIS_PORT..."

CONNECTION_CHECK=$(redis_cli PING)

if [ "$CONNECTION_CHECK" != "PONG" ]; then
    log "!!! ERROR: Initial connection to $REDIS_HOST:$REDIS_PORT failed. !!!"
    log "Possible causes:"
    log "  - Redis service is not running."
    log "  - Network firewall blocking port $REDIS_PORT."
    log "  - Incorrect REDIS_HOST or REDIS_PORT configuration."
    if [ -n "$REDIS_AUTH_PARAMS" ]; then
        log "  - Incorrect authentication password."
    fi
    log "Output received from server check: $CONNECTION_CHECK"
    exit 1
fi

log "[CHECK] Initial connection successful (PONG)."

# =================================================================
# 2. ARCHITECTURE DETECTION AND NODE DISCOVERY
# =================================================================

log "### STARTING REDIS DISCOVERY AND SIZING ###"
log "Initial Host: $REDIS_HOST:$REDIS_PORT"

ARCHITECTURE="STANDALONE"

# Check for CLUSTER
CLUSTER_INFO=$(redis_cli INFO cluster | grep 'cluster_enabled:1')
if [ -n "$CLUSTER_INFO" ]; then
    ARCHITECTURE="CLUSTER"
    log "[INFO] Architecture detected: Redis Cluster"
fi

# If not CLUSTER, check for SENTINEL
if [ "$ARCHITECTURE" == "STANDALONE" ]; then
    SENTINEL_INFO=$(redis_cli INFO server | grep 'redis_mode:sentinel')
    if [ -n "$SENTINEL_INFO" ]; then
        ARCHITECTURE="SENTINEL"
        log "[INFO] Architecture detected: Redis Sentinel"
    else
        log "[INFO] Architecture detected: Redis Standalone"
    fi
fi

if [ "$ARCHITECTURE" == "CLUSTER" ]; then
    CLUSTER_NODES=$(redis_cli cluster nodes | awk '{print $2}' | cut -d '@' -f 1)

    for NODE in $CLUSTER_NODES; do
        NODES_TO_SCAN+=("$NODE")
    done

elif [ "$ARCHITECTURE" == "SENTINEL" ]; then
    # === CORRECCIÓN: Extracción robusta de los nombres de los masters ===
    MASTER_NAMES=$(redis_cli SENTINEL masters | awk '/name/ {getline; print}' | sed 's/"//g')

    for MASTER_NAME in $MASTER_NAMES; do
        # 1. Get Master node address
        MASTER_RAW=$(redis_cli SENTINEL get-master-addr-by-name "$MASTER_NAME")

        # Check if the Sentinel successfully found the Master's IP and Port
        if [ -n "$MASTER_RAW" ]; then
            MASTER_IP=$(echo "$MASTER_RAW" | head -n 1)
            MASTER_PORT=$(echo "$MASTER_RAW" | tail -n 1)

            # 2. Add Master node only if IP and Port are extracted
            if [ -n "$MASTER_IP" ] && [ -n "$MASTER_PORT" ]; then
                NODES_TO_SCAN+=("$MASTER_IP:$MASTER_PORT")
                log "[INFO] Discovered Master: $MASTER_IP:$MASTER_PORT"
            else
                log "[WARNING] Could not extract IP/Port for Master '$MASTER_NAME'."
                continue # Skip to next master if info is incomplete
            fi

            # 3. Get Slave nodes addresses (Only if Master was successfully found)
            SLAVE_INFO=$(redis_cli SENTINEL slaves "$MASTER_NAME")

            SLAVE_IPS=$(echo "$SLAVE_INFO" | awk '/^ip / {print $2}' | cut -d ',' -f 1)
            SLAVE_PORTS=$(echo "$SLAVE_INFO" | awk '/^port / {print $2}' | cut -d ',' -f 1)

            i=1
            for IP in $SLAVE_IPS; do
                PORT=$(echo "$SLAVE_PORTS" | sed -n "$i p")
                NODES_TO_SCAN+=("$IP:$PORT")
                i=$((i + 1))
            done
        else
            log "[WARNING] SENTINEL get-master-addr-by-name returned empty for '$MASTER_NAME'."
        fi
    done

# If Standalone, add the configuration host to the scan list.
elif [ "$ARCHITECTURE" == "STANDALONE" ]; then
    NODES_TO_SCAN+=("$REDIS_HOST:$REDIS_PORT")
fi

# Remove duplicates and empty entries
NODES_TO_SCAN=($(printf "%s\n" "${NODES_TO_SCAN[@]}" | sort -u))

log "[INFO] Data nodes to scan (${#NODES_TO_SCAN[@]} total): ${NODES_TO_SCAN[*]}"
log ""

# =================================================================
# 3. EXTRACTION OF KEY METRICS PER NODE
# =================================================================
# (Rest of the script follows, using the corrected $REDIS_AUTH_PARAMS pattern)
for NODE in "${NODES_TO_SCAN[@]}"; do
    HOST=$(echo "$NODE" | cut -d ':' -f 1)
    PORT=$(echo "$NODE" | cut -d ':' -f 2)

    log "--- STARTING SCAN: $HOST:$PORT ---"

    # Execute INFO on the current node
    INFO_OUTPUT=$(redis-cli -h "$HOST" -p "$PORT" $REDIS_AUTH_PARAMS INFO all 2>/dev/null)

    # --- Core Metrics (Role, QPS, Memory) ---
    ROLE=$(echo "$INFO_OUTPUT" | grep 'role:' | cut -d ':' -f 2 | tr -d '\r' | tr -d ' ')
    QPS=$(echo "$INFO_OUTPUT" | grep 'instantaneous_ops_per_sec:' | cut -d ':' -f 2 | tr -d '\r' | tr -d ' ')
    USED_MEMORY=$(echo "$INFO_OUTPUT" | grep 'used_memory_human:' | cut -d ':' -f 2 | tr -d '\r' | tr -d ' ')
    USED_MEMORY_RSS=$(echo "$INFO_OUTPUT" | grep 'used_memory_rss_human:' | cut -d ':' -f 2 | tr -d '\r' | tr -d ' ')

    log "  > ROLE: $ROLE"
    log "  > QPS (RPS): $QPS"
    log "  > Used Memory: $USED_MEMORY (RSS: $USED_MEMORY_RSS)"

    # --- A. Cache Efficiency and Health Checks ---
    log ""
    log "  >> A. CACHE EFFICIENCY AND HEALTH"

    # 1. Cache Hit Ratio (Robust to empty values)
    HITS=$(echo "$INFO_OUTPUT" | grep 'keyspace_hits:' | cut -d ':' -f 2 | tr -d '\r' | tr -d ' ' || echo "0")
    MISSES=$(echo "$INFO_OUTPUT" | grep 'keyspace_misses:' | cut -d ':' -f 2 | tr -d '\r' | tr -d ' ' || echo "0")

    HITS="${HITS:-0}"
    MISSES="${MISSES:-0}"

    if [ "$HITS" -ne 0 ] || [ "$MISSES" -ne 0 ]; then
        TOTAL_LOOKUPS=$((HITS + MISSES))
        HIT_RATIO_PERC=$(awk "BEGIN {printf \"%.2f\", ( ( $HITS / $TOTAL_LOOKUPS ) * 100 )}")
        log "    > Cache Hit Ratio (Goal > 90%): $HIT_RATIO_PERC%"
    else
        log "    > Cache Hit Ratio: N/A (No lookups recorded)"
    fi

    # 2. Evicted Keys (Sizing Failure Indicator)
    EVICTED=$(echo "$INFO_OUTPUT" | grep 'evicted_keys:' | cut -d ':' -f 2 | tr -d '\r' | tr -d ' ')
    log "    > Evicted Keys (Check for memory pressure): $EVICTED"

    # 3. CPU Usage
    USED_CPU_USER=$(echo "$INFO_OUTPUT" | grep 'used_cpu_user:' | cut -d ':' -f 2 | tr -d '\r' | tr -d ' ')
    USED_CPU_SYS=$(echo "$INFO_OUTPUT" | grep 'used_cpu_sys:' | cut -d ':' -f 2 | tr -d '\r' | tr -d ' ')
    log "    > Used CPU: User=$USED_CPU_USER, System=$USED_CPU_SYS"

    # 4. Master Link Status (Relevant for Slaves)
    if [ "$ROLE" == "slave" ]; then
        LINK_STATUS=$(echo "$INFO_OUTPUT" | grep 'master_link_status:' | cut -d ':' -f 2 | tr -d '\r' | tr -d ' ')
        LINK_DOWN=$(echo "$INFO_OUTPUT" | grep 'master_link_down_since_seconds:' | cut -d ':' -f 2 | tr -d '\r' | tr -d ' ')
        log "    > Master Link Status: $LINK_STATUS"
        if [ "$LINK_STATUS" == "down" ] && [ -n "$LINK_DOWN" ] && [ "$LINK_DOWN" -ne 0 ]; then
            log "    > WARNING: Link Down for $LINK_DOWN seconds!"
        fi
    fi

    # --- B. Keyspace (Data Volume per DB) ---
    log ""
    log "  >> B. KEYSPACE (Data Volume per DB)"

    KEYSPACES=$(echo "$INFO_OUTPUT" | grep '^db[0-9]*:')
    if [ -n "$KEYSPACES" ]; then
        KEYSPACE=$(echo "$KEYSPACES" | tr -d '\r' | sed 's/^/      - /')
        log "$KEYSPACE"
    else
        log "      - No keyspace data found."
    fi

    # --- C. Command Usage Statistics ---
    log ""
    log "  >> C. COMMAND USAGE STATISTICS (Since last reset/startup)"

    CMDSTATS=$(redis_cli INFO commandstats | grep 'cmdstat_')

    if [ -n "$CMDSTATS" ]; then
        # Top 10 Most Called Commands (by 'calls')
        TOP10=$(echo "$CMDSTATS" | grep -o 'cmdstat_[^:]*:calls=[0-9]*' | sed 's/cmdstat_//' | sort -t '=' -k 2 -nr | head -n 10 | sed 's/^/      - /')
        log "    > Top 10 Most Called Commands (calls=XXX):"
        log "$TOP10"

        # Top 10 Commands by Average Latency (by 'usec_per_call')
        TOP10=$(echo "$CMDSTATS" | grep -o 'cmdstat_[^:]*:.*usec_per_call=[0-9.]*' | sed 's/cmdstat_//' | sort -t '=' -k 2 -nr | head -n 10 | sed 's/^/      - /')
        log "    > Top 10 Commands by Average Latency (usec_per_call=XXX):"
        log "$TOP10"
    else
        log "    - COMMANDSTATS section not available or empty."
    fi

    log "--- END SCAN: $HOST:$PORT ---"
    log ""

done

echo "### PROCESS COMPLETED. REPORT IN: $OUTPUT_FILE ###"
