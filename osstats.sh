#!/bin/bash

# =================================================================
# REDIS ADVANCED SIZING SCRIPT (BASH) - V3.3 (Sentinel Fix)
# Fix: Robust Master Name extraction in Sentinel mode.
# =================================================================

# --- 0. CONNECTION CONFIGURATION (ADJUST AS NEEDED) ---
REDIS_HOST="127.0.0.1"
REDIS_PORT="6479"
REDIS_AUTH_PARAMS=""
# REDIS_AUTH_PARAMS="-a your_password"

# Use database name...
OUTPUT_FILE="redis_sizing_report_$(date +%Y%m%d).txt"

# =================================================================
# 1. DEPENDENCY AND CONNECTION CHECK
# =================================================================
NODES_TO_SCAN=() # Array of data nodes to inspect

# Check 1: Is redis-cli installed?
if ! command -v redis-cli &>/dev/null; then
    echo "!!! ERROR: The 'redis-cli' command was not found. !!!" | tee "$OUTPUT_FILE"
    echo "!!! Please ensure the Redis Command Line Interface is installed and available in the system PATH. !!!" | tee -a "$OUTPUT_FILE"
    exit 1
fi

# Check 2: Is the connection successful?
echo "[CHECK] Attempting initial connection to $REDIS_HOST:$REDIS_PORT..." | tee -a "$OUTPUT_FILE"

CONNECTION_CHECK=$(redis-cli -t 5 -h "$REDIS_HOST" -p "$REDIS_PORT" $REDIS_AUTH_PARAMS PING 2>/dev/null)

if [ "$CONNECTION_CHECK" != "PONG" ]; then
    echo "!!! ERROR: Initial connection to $REDIS_HOST:$REDIS_PORT failed. !!!" | tee -a "$OUTPUT_FILE"
    echo "Possible causes:" | tee -a "$OUTPUT_FILE"
    echo "  - Redis service is not running." | tee -a "$OUTPUT_FILE"
    echo "  - Network firewall blocking port $REDIS_PORT." | tee -a "$OUTPUT_FILE"
    echo "  - Incorrect REDIS_HOST or REDIS_PORT configuration." | tee -a "$OUTPUT_FILE"
    if [ -n "$REDIS_AUTH_PARAMS" ]; then
        echo "  - Incorrect authentication password." | tee -a "$OUTPUT_FILE"
    fi
    echo "Output received from server check: $CONNECTION_CHECK" | tee -a "$OUTPUT_FILE"
    exit 1
fi

echo "[CHECK] Initial connection successful (PONG)." | tee -a "$OUTPUT_FILE"

# =================================================================
# 2. ARCHITECTURE DETECTION AND NODE DISCOVERY
# =================================================================

echo "### STARTING REDIS DISCOVERY AND SIZING ###" | tee -a "$OUTPUT_FILE"
echo "Initial Host: $REDIS_HOST:$REDIS_PORT" | tee -a "$OUTPUT_FILE"

ARCHITECTURE="STANDALONE"

# Check for CLUSTER
CLUSTER_INFO=$(redis-cli -h "$REDIS_HOST" -p "$REDIS_PORT" $REDIS_AUTH_PARAMS INFO cluster 2>/dev/null | grep 'cluster_enabled:1')
if [ -n "$CLUSTER_INFO" ]; then
    ARCHITECTURE="CLUSTER"
    echo "[INFO] Architecture detected: Redis Cluster" | tee -a "$OUTPUT_FILE"
fi

# If not CLUSTER, check for SENTINEL
if [ "$ARCHITECTURE" == "STANDALONE" ]; then
    SENTINEL_INFO=$(redis-cli -h "$REDIS_HOST" -p "$REDIS_PORT" $REDIS_AUTH_PARAMS INFO server 2>/dev/null | grep 'redis_mode:sentinel')
    if [ -n "$SENTINEL_INFO" ]; then
        ARCHITECTURE="SENTINEL"
        echo "[INFO] Architecture detected: Redis Sentinel" | tee -a "$OUTPUT_FILE"
    else
        echo "[INFO] Architecture detected: Redis Standalone" | tee -a "$OUTPUT_FILE"
    fi
fi

if [ "$ARCHITECTURE" == "CLUSTER" ]; then
    CLUSTER_NODES=$(redis-cli -h "$REDIS_HOST" -p "$REDIS_PORT" $REDIS_AUTH_PARAMS cluster nodes 2>/dev/null | awk '{print $2}' | cut -d '@' -f 1)

    for NODE in $CLUSTER_NODES; do
        NODES_TO_SCAN+=("$NODE")
    done

elif [ "$ARCHITECTURE" == "SENTINEL" ]; then
    # === CORRECCIÓN: Extracción robusta de los nombres de los masters ===
    MASTER_NAMES=$(redis-cli -h "$REDIS_HOST" -p "$REDIS_PORT" $REDIS_AUTH_PARAMS SENTINEL masters 2>/dev/null | awk '/name/ {getline; print}' | sed 's/"//g')

    for MASTER_NAME in $MASTER_NAMES; do
        # 1. Get Master node address
        MASTER_RAW=$(redis-cli -h "$REDIS_HOST" -p "$REDIS_PORT" $REDIS_AUTH_PARAMS SENTINEL get-master-addr-by-name "$MASTER_NAME" 2>/dev/null)

        # Check if the Sentinel successfully found the Master's IP and Port
        if [ -n "$MASTER_RAW" ]; then
            MASTER_IP=$(echo "$MASTER_RAW" | head -n 1)
            MASTER_PORT=$(echo "$MASTER_RAW" | tail -n 1)

            # 2. Add Master node only if IP and Port are extracted
            if [ -n "$MASTER_IP" ] && [ -n "$MASTER_PORT" ]; then
                NODES_TO_SCAN+=("$MASTER_IP:$MASTER_PORT")
                echo "[INFO] Discovered Master: $MASTER_IP:$MASTER_PORT" | tee -a "$OUTPUT_FILE"
            else
                echo "[WARNING] Could not extract IP/Port for Master '$MASTER_NAME'." | tee -a "$OUTPUT_FILE"
                continue # Skip to next master if info is incomplete
            fi

            # 3. Get Slave nodes addresses (Only if Master was successfully found)
            SLAVE_INFO=$(redis-cli -h "$REDIS_HOST" -p "$REDIS_PORT" $REDIS_AUTH_PARAMS SENTINEL slaves "$MASTER_NAME" 2>/dev/null)

            SLAVE_IPS=$(echo "$SLAVE_INFO" | awk '/^ip / {print $2}' | cut -d ',' -f 1)
            SLAVE_PORTS=$(echo "$SLAVE_INFO" | awk '/^port / {print $2}' | cut -d ',' -f 1)

            i=1
            for IP in $SLAVE_IPS; do
                PORT=$(echo "$SLAVE_PORTS" | sed -n "$i p")
                NODES_TO_SCAN+=("$IP:$PORT")
                i=$((i + 1))
            done
        else
            echo "[WARNING] SENTINEL get-master-addr-by-name returned empty for '$MASTER_NAME'." | tee -a "$OUTPUT_FILE"
        fi
    done

# If Standalone, add the configuration host to the scan list.
elif [ "$ARCHITECTURE" == "STANDALONE" ]; then
    NODES_TO_SCAN+=("$REDIS_HOST:$REDIS_PORT")
fi

# Remove duplicates and empty entries
NODES_TO_SCAN=($(printf "%s\n" "${NODES_TO_SCAN[@]}" | sort -u))

echo "[INFO] Data nodes to scan (${#NODES_TO_SCAN[@]} total): ${NODES_TO_SCAN[*]}" | tee -a "$OUTPUT_FILE"
echo "" | tee -a "$OUTPUT_FILE"

# =================================================================
# 3. EXTRACTION OF KEY METRICS PER NODE
# =================================================================
# (Rest of the script follows, using the corrected $REDIS_AUTH_PARAMS pattern)
for NODE in "${NODES_TO_SCAN[@]}"; do
    HOST=$(echo "$NODE" | cut -d ':' -f 1)
    PORT=$(echo "$NODE" | cut -d ':' -f 2)

    echo "--- STARTING SCAN: $HOST:$PORT ---" | tee -a "$OUTPUT_FILE"

    # Execute INFO on the current node
    INFO_OUTPUT=$(redis-cli -h "$HOST" -p "$PORT" $REDIS_AUTH_PARAMS INFO all 2>/dev/null)

    # --- Core Metrics (Role, QPS, Memory) ---
    ROLE=$(echo "$INFO_OUTPUT" | grep 'role:' | cut -d ':' -f 2 | tr -d '\r' | tr -d ' ')
    QPS=$(echo "$INFO_OUTPUT" | grep 'instantaneous_ops_per_sec:' | cut -d ':' -f 2 | tr -d '\r' | tr -d ' ')
    USED_MEMORY=$(echo "$INFO_OUTPUT" | grep 'used_memory_human:' | cut -d ':' -f 2 | tr -d '\r' | tr -d ' ')
    USED_MEMORY_RSS=$(echo "$INFO_OUTPUT" | grep 'used_memory_rss_human:' | cut -d ':' -f 2 | tr -d '\r' | tr -d ' ')

    echo "  > ROLE: $ROLE" | tee -a "$OUTPUT_FILE"
    echo "  > QPS (RPS): $QPS" | tee -a "$OUTPUT_FILE"
    echo "  > Used Memory: $USED_MEMORY (RSS: $USED_MEMORY_RSS)" | tee -a "$OUTPUT_FILE"

    # --- A. Cache Efficiency and Health Checks ---
    echo "" | tee -a "$OUTPUT_FILE"
    echo "  >> A. CACHE EFFICIENCY AND HEALTH" | tee -a "$OUTPUT_FILE"

    # 1. Cache Hit Ratio (Robust to empty values)
    HITS=$(echo "$INFO_OUTPUT" | grep 'keyspace_hits:' | cut -d ':' -f 2 | tr -d '\r' | tr -d ' ' || echo "0")
    MISSES=$(echo "$INFO_OUTPUT" | grep 'keyspace_misses:' | cut -d ':' -f 2 | tr -d '\r' | tr -d ' ' || echo "0")

    HITS="${HITS:-0}"
    MISSES="${MISSES:-0}"

    if [ "$HITS" -ne 0 ] || [ "$MISSES" -ne 0 ]; then
        TOTAL_LOOKUPS=$((HITS + MISSES))
        HIT_RATIO_PERC=$(awk "BEGIN {printf \"%.2f\", ( ( $HITS / $TOTAL_LOOKUPS ) * 100 )}")
        echo "    > Cache Hit Ratio (Goal > 90%): $HIT_RATIO_PERC%" | tee -a "$OUTPUT_FILE"
    else
        echo "    > Cache Hit Ratio: N/A (No lookups recorded)" | tee -a "$OUTPUT_FILE"
    fi

    # 2. Evicted Keys (Sizing Failure Indicator)
    EVICTED=$(echo "$INFO_OUTPUT" | grep 'evicted_keys:' | cut -d ':' -f 2 | tr -d '\r' | tr -d ' ')
    echo "    > Evicted Keys (Check for memory pressure): $EVICTED" | tee -a "$OUTPUT_FILE"

    # 3. CPU Usage
    USED_CPU_USER=$(echo "$INFO_OUTPUT" | grep 'used_cpu_user:' | cut -d ':' -f 2 | tr -d '\r' | tr -d ' ')
    USED_CPU_SYS=$(echo "$INFO_OUTPUT" | grep 'used_cpu_sys:' | cut -d ':' -f 2 | tr -d '\r' | tr -d ' ')
    echo "    > Used CPU: User=$USED_CPU_USER, System=$USED_CPU_SYS" | tee -a "$OUTPUT_FILE"

    # 4. Master Link Status (Relevant for Slaves)
    if [ "$ROLE" == "slave" ]; then
        LINK_STATUS=$(echo "$INFO_OUTPUT" | grep 'master_link_status:' | cut -d ':' -f 2 | tr -d '\r' | tr -d ' ')
        LINK_DOWN=$(echo "$INFO_OUTPUT" | grep 'master_link_down_since_seconds:' | cut -d ':' -f 2 | tr -d '\r' | tr -d ' ')
        echo "    > Master Link Status: $LINK_STATUS" | tee -a "$OUTPUT_FILE"
        if [ "$LINK_STATUS" == "down" ] && [ -n "$LINK_DOWN" ] && [ "$LINK_DOWN" -ne 0 ]; then
            echo "    > WARNING: Link Down for $LINK_DOWN seconds!" | tee -a "$OUTPUT_FILE"
        fi
    fi

    # --- B. Keyspace (Data Volume per DB) ---
    echo "" | tee -a "$OUTPUT_FILE"
    echo "  >> B. KEYSPACE (Data Volume per DB)" | tee -a "$OUTPUT_FILE"

    KEYSPACES=$(echo "$INFO_OUTPUT" | grep '^db[0-9]*:')

    if [ -n "$KEYSPACES" ]; then
        echo "$KEYSPACES" | tr -d '\r' | sed 's/^/      - /' | tee -a "$OUTPUT_FILE"
    else
        echo "      - No keyspace data found." | tee -a "$OUTPUT_FILE"
    fi

    # --- C. Command Usage Statistics ---
    echo "" | tee -a "$OUTPUT_FILE"
    echo "  >> C. COMMAND USAGE STATISTICS (Since last reset/startup)" | tee -a "$OUTPUT_FILE"

    CMDSTATS=$(redis-cli -h "$HOST" -p "$PORT" $REDIS_AUTH_PARAMS INFO commandstats 2>/dev/null | grep 'cmdstat_')

    if [ -n "$CMDSTATS" ]; then
        # Top 10 Most Called Commands (by 'calls')
        echo "    > Top 10 Most Called Commands (calls=XXX):" | tee -a "$OUTPUT_FILE"
        echo "$CMDSTATS" | grep -o 'cmdstat_[^:]*:calls=[0-9]*' | sed 's/cmdstat_//' | sort -t '=' -k 2 -nr | head -n 10 | sed 's/^/      - /' | tee -a "$OUTPUT_FILE"

        # Top 10 Commands by Average Latency (by 'usec_per_call')
        echo "    > Top 10 Commands by Average Latency (usec_per_call=XXX):" | tee -a "$OUTPUT_FILE"
        echo "$CMDSTATS" | grep -o 'cmdstat_[^:]*:.*usec_per_call=[0-9.]*' | sed 's/cmdstat_//' | sort -t '=' -k 2 -nr | head -n 10 | sed 's/^/      - /' | tee -a "$OUTPUT_FILE"
    else
        echo "    - COMMANDSTATS section not available or empty." | tee -a "$OUTPUT_FILE"
    fi

    # --- D. Key Types and Big Keys Analysis (SKIPPED for non-intrusive safety) ---
    echo "" | tee -a "$OUTPUT_FILE"
    echo "  >> D. KEY TYPES AND BIG KEYS ANALYSIS SKIPPED (Security/Performance Policy)" | tee -a "$OUTPUT_FILE"

    echo "--- END SCAN: $HOST:$PORT ---" | tee -a "$OUTPUT_FILE"
    echo "" | tee -a "$OUTPUT_FILE"

done

echo "### PROCESS COMPLETED. REPORT IN: $OUTPUT_FILE ###"
