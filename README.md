# Redis Sizing Data Collection: Non-Intrusive Execution Guide

## Overview

This guide details the procedure for collecting essential sizing data
from your Open Source Redis instances. This script is engineered for
**minimal impact** on performance during peak traffic, making it safe
for use in production CPD environments.

It utilizes a lightweight **Bash Shell Script** (named `ossstats.sh`)
and the native `redis-cli` tool. The script automatically detects the
topology (**Standalone, Sentinel, or Cluster**) and gathers metrics
from all discovered Master and Slave nodes.

---

## 1. Safety and Performance Guarantee (FAQ)

### Q1.1: Why is this script considered safe during high traffic?

The script is designed to be **highly non-intrusive** because it
relies almost exclusively on the `INFO` command, which is an **O(1)**
(constant time) operation, meaning its execution cost does not increase
with the size of your dataset.

### Q1.2: Which performance-intensive operation was removed?

The analysis of key types and big keys (using the Redis `--bigkeys`
utility, based on `SCAN`) has been **intentionally removed** from this
version of the script.

This guarantees that the script avoids operations that, while non-
blocking, consume significant CPU resources and could introduce minor
latency during high-load periods.

### Q1.3: What are the dependencies?

- **Bash Shell:** Standard in Unix-like environments.
- **`redis-cli`:** The native Redis Command Line Interface tool.
- **Standard Utilities:** Common tools like `grep`, `awk`, `cut`, etc.

### Q1.4: Network Requirements?

The execution server only requires **outbound TCP connectivity** to the
Redis port of all discovered nodes. No internet access is required.

---

## 2. Execution Guide

### Step 1: Configuration

1.  Copy the provided script content and save it as `ossstats.sh`.
2.  **Edit the Configuration section** (`REDIS_HOST`, `REDIS_PORT`, and
    optionally `REDIS_AUTH`) at the top of the file to match your
    environment. The initial host can be any node in the topology.

### Step 2: Run the Script

1.  Set the execution permission:
    ```bash
    chmod +x ossstats.sh
    ```
2.  Execute the script:
    ```bash
    ./ossstats.sh
    ```

The report will be generated in the file:
`redis_sizing_report_YYYYMMDD_HHMMSS.txt`.

---

## 3. Key Metrics Extracted

The report provides critical data for CPU and RAM sizing, as well as
service health:

| Section          | Metric Field           | Sizing Relevance                                                                        |
| :--------------- | :--------------------- | :-------------------------------------------------------------------------------------- |
| **Core**         | **QPS (RPS)**          | **CPU Sizing.** Instantaneous command rate.                                             |
| **Core**         | **Used Memory / RSS**  | **RAM Sizing.** Data size and fragmentation level.                                      |
| **Health (A)**   | **Cache Hit Ratio**    | **Efficiency.** Must be high (e.g., > 90%) to confirm caching is effective.             |
| **Health (A)**   | **Evicted Keys**       | **Sizing Check.** If > 0, your instance is undersized on RAM.                           |
| **Usage (C)**    | **Command Statistics** | **Performance.** Identifies the top 10 most frequent and most latent commands.          |
| **Keyspace (B)** | **All DBs**            | **Data Distribution.** Total keys and TTLs for every virtual database (db0, db1, etc.). |

**Recommendation:** Run the script during **peak load periods** to
capture the maximum resource utilization for the most accurate sizing.
