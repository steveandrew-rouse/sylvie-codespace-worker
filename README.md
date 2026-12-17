# Sylvie Codespace Worker

This private repository runs Sylvie's cloud coder model in a GitHub Codespace.

- `.devcontainer/devcontainer.json` forwards port `11434` publicly and pulls the model at start.
- Model: `qwen2.5-coder:7b` served by Ollama with an OpenAI-compatible API.
- Local Sylvie starts this Codespace on launch via `native/codespace-worker.ps1` and uses it first when it is reachable.
