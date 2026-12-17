# Sylvie Codespace Worker

This public repository runs Sylvie's cloud coder model in a GitHub Codespace.

- Machine: 4 cores, 16 GB RAM, 32 GB disk.
- Model: `qwen2.5-coder:14b` (~9 GB, fits the 15 GB cloud space) served by Ollama with an OpenAI-compatible API.
- `.devcontainer/start-worker.sh` installs Ollama, pulls the model, opens a public Cloudflare tunnel to port `11434`, and writes the tunnel URL to `worker-url.txt`.
- Local Sylvie reads `worker-url.txt`, starts the Codespace when needed, and uses it first when it is reachable.
