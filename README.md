# Sylvie Codespace Worker

This private repository runs Sylvie's cloud coder model in a GitHub Codespace.

- Machine: 4 cores, 16 GB RAM, 32 GB disk.
- Model: `qwen2.5-coder:14b` (~9 GB, fits the 15 GB cloud space) served by Ollama with an OpenAI-compatible API.
- `.devcontainer/devcontainer.json` forwards port `11434` publicly and pulls the model at start.
- Local Sylvie starts this Codespace on launch via `native/codespace-worker.ps1` and uses it first when it is reachable.
