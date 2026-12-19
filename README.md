# Sylvie Codespace Worker

This public repository runs Sylvie's cloud coder model in a GitHub Codespace.

- Machine: 4 cores, 16 GB RAM, 32 GB disk.
- Model: `qwen2.5-coder:7b` (~4.7 GB) served by Ollama.
- `worker-rs/` is the Sylvie worker, written in Rust with only the standard library. It listens on port `8642` and gives Sylvie an OpenAI-compatible API: `GET /health`, `GET /v1/models` and `POST /v1/chat/completions`. It forwards chat requests to Ollama on port `11434`.
- `.devcontainer/start-worker.sh` installs Ollama and Rust, starts Ollama, builds and starts the Rust worker, opens a public Cloudflare tunnel to the Rust worker, and writes the tunnel URL to `worker-url.txt`. If the Rust build fails, it falls back to tunneling Ollama directly.
- `worker-status.txt` shows the last start lines, including `engine=rust` when the Rust worker is in use.
- Local Sylvie reads `worker-url.txt` and uses the worker first when it is reachable.
