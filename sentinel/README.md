```markdown
# tmux-based Redis Sentinel helper

This set of scripts helps you create a minimal local Redis+Sentinel setup using tmux for development and testing.

Files

- start-tmux-redis-sentinel.sh — starts a tmux session and launches:
  - 1 Redis master
  - 2 Redis replicas
  - 3 Redis Sentinel instances monitoring the master
    It writes per-instance configuration, log and pid files under a working directory (default: ./redis-sentinel-data).
- stop-tmux-redis-sentinel.sh — stops the tmux session, attempts graceful shutdown of Redis and Sentinel processes (via redis-cli when possible), falls back to terminating PIDs discovered in pid files or by ps, and can remove the working directory if requested.
- README.md — this file.

Requirements

- tmux
- redis-server
- redis-sentinel (installed as part of Redis distribution; started via `redis-sentinel <conf>`)
- redis-cli
- bash

Design & assumptions

- All instances bind to 127.0.0.1 (local only).
- Default ports:
  - master: BASE_PORT (default 6379)
  - replicas: BASE_PORT+1, BASE_PORT+2
  - sentinels: BASE_PORT+100, BASE_PORT+101, BASE_PORT+102
- The start script creates PID files under the WORKDIR (e.g., redis-6379.pid, sentinel-6479.pid).
- The stop script first kills the tmux session, then tries graceful SHUTDOWN on Redis/Sentinel via redis-cli. If that fails it uses pidfiles or falls back to ps-based detection and SIGTERM/SIGKILL.
- The sentinel configuration uses `sentinel monitor mymaster 127.0.0.1 <master_port> 2` (quorum 2) — suitable for 3 sentinels monitoring one master.

Usage examples

1. Start the setup (default base port 6379):
   chmod +x start-tmux-redis-sentinel.sh
   ./start-tmux-redis-sentinel.sh -s redis-sentinel -w ./redis-sentinel-data -p 6379

Attach to the tmux session:
tmux attach -t redis-sentinel

You will see separate windows:

- redis-6379 (master)
- redis-6380 (replica)
- redis-6381 (replica)
- sentinel-6479
- sentinel-6480
- sentinel-6481

Use one of the sentinel ports to test with redis-benchmark and osstats.sh

Testing
Use redis benchmark for example:

2. Stop and clean up:
   chmod +x stop-tmux-redis-sentinel.sh
   ./stop-tmux-redis-sentinel.sh -s redis-sentinel -w ./redis-sentinel-data -p 6379 --remove-data

Notes and troubleshooting

- If a sentinel or redis instance does not start, inspect the log files under WORKDIR (redis-_.log, sentinel-_.log).
- If ports are in use, start with a different base port (-p).
- Sentinel requires an odd number of sentinels for robust failover quorum decisions. This setup uses 3 sentinels.
- The scripts are meant for local testing only; they disable protected-mode and bind to loopback. Do not expose this to untrusted networks.

Extensions you may want

- Add authentication (requirepass / masterauth) for production-like setups.
- Use separate IPs or Docker containers for more realistic topology.
- Add "force" option to overwrite existing tmux sessions/WORKDIR.
- Add a small health-check loop or wait-for-ready logic in start script to ensure replicas are promoted/reconfigured correctly before declaring success.

License
Use and adapt as needed for local development and testing.
```
