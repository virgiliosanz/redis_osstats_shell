# tmux-based Redis Cluster helper

This small system provides two scripts to create and destroy a local Redis Cluster using tmux. The scripts are intentionally simple and designed for local development, testing and demonstration.

Files:

- start-tmux-redis-cluster.sh — starts a tmux session, launches N redis-server instances (each with its own config/log), and runs `redis-cli --cluster create ...` inside tmux to form the cluster.
- stop-tmux-redis-cluster.sh — kills the tmux session and optionally removes the working directory used for configs/logs.
- README.md — this file.

Requirements

- tmux
- redis-server
- redis-cli (the redis client that includes the `--cluster` helper)
- bash (POSIX shell should work but scripts use bash features)

Notes and assumptions

- Instances bind to 127.0.0.1 (loopback). This is intended for local clusters only.
- Each redis node uses its own configuration file under the working directory (default: ./redis-cluster-data).
- The scripts do not attempt to run with root privileges. Make sure ports are free and available.
- The cluster creation command is executed in a new tmux window; the script pipes "yes" to the interactive prompt to confirm shard assignment.
- The script tries to choose a sensible replicas-per-master value:
  - If the requested node count is divisible by 3, the script prefers 3 masters and computes replicas per master as (N/3)-1. Examples:
    - 3 nodes -> 3 masters, replicas=0
    - 6 nodes -> 3 masters, replicas=1
    - 9 nodes -> 3 masters, replicas=2
  - If the node count is not divisible by 3 the script falls back to replicas=0 (all masters). This may be an undesirable topology but keeps behavior predictable. You can modify the script to force a different replica layout.
- Minimum nodes: 3 (Redis Cluster requires at least 3 masters).

Usage examples

1. Start a 6-node cluster, base port 7000:
   chmod +x start-tmux-redis-cluster.sh
   ./start-tmux-redis-cluster.sh -n 6 -p 7000 -s redis-cluster

This will:

- create ./redis-cluster-data
- create configs like ./redis-cluster-data/redis-7000.conf, redis-7001.conf, ...
- start each redis-server in its own tmux window
- open a final tmux window that runs the cluster creation command

Attach to the session:

$ tmux attach -t redis-cluster

Testing with redis-benchmark:

$ redis-benchmark -p 7000 -c 10 -n 100000 -r 100000000 --cluster

2. Stop and optionally remove data:
   chmod +x stop-tmux-redis-cluster.sh
   ./stop-tmux-redis-cluster.sh -s redis-cluster --remove-data

Troubleshooting

- If tmux reports that the session already exists, kill it manually: tmux kill-session -t <session>
- If the redis-cli cluster create fails, check each redis log under the working directory and verify each redis-server is running and reachable on 127.0.0.1:PORT.
- If you want more control over replicas and masters, edit the start script and adjust the replica heuristic or pass a custom cluster creation command in the script.

Security

- The configuration sets `protected-mode no` and `bind 127.0.0.1`. Only use this setup on trusted local machines. Do not expose this cluster to untrusted networks.

Extending

- Add a --force flag to overwrite existing tmux sessions.
- Add a mode to create external configuration (authentication, ACLs).
- Add systemd or docker-compose alternative deployment workflows.

License

- Use and modify as you like for local development.
