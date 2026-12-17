# Sylvie Codespace Worker

This public repository runs Sylvie's cloud coder model in a GitHub Codespace.

- Machine: 4 cores, 16 GB RAM, 32 GB disk.
- Model: `qwen2.5-coder:7b` (~4.7 GB) served by Ollama, leaving room inside the 15 GB cloud space.
- `.devcontainer/start-worker.sh` installs Ollama, starts the model, opens a public Cloudflare tunnel to port `11434`, and writes the tunnel URL to `worker-url.txt`.
- Local Sylvie reads `worker-url.txt`, starts the Codespace when needed, and uses it first when it is reachable.
