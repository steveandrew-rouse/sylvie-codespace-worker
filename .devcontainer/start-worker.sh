#!/usr/bin/env bash
# Sylvie Codespace coder worker: installs Ollama, pulls the coding model, serves OpenAI API on 11434.
set -u
MODEL="${SYLVIE_CODER_MODEL:-qwen2.5-coder:14b}"
LOG="/tmp/sylvie-worker.log"
exec >>"$LOG" 2>&1
echo "[sylvie-worker] $(date) starting with model $MODEL"

if ! command -v curl >/dev/null 2>&1; then
  sudo apt-get update -y && sudo apt-get install -y curl ca-certificates
fi

if ! command -v ollama >/dev/null 2>&1; then
  echo "[sylvie-worker] installing Ollama"
  curl -fsSL https://ollama.com/install.sh | sh || true
fi

if ! command -v ollama >/dev/null 2>&1; then
  echo "[sylvie-worker] installing Ollama into user home"
  mkdir -p "$HOME/.local"
  curl -fsSL https://ollama.com/download/ollama-linux-amd64.tgz -o /tmp/ollama.tgz
  tar -C "$HOME/.local" -xzf /tmp/ollama.tgz
  export PATH="$HOME/.local/bin:$PATH"
fi

# Remove a wrong-size model if an older default was left in the home folder.
if ollama list 2>/dev/null | awk '{print $1}' | grep -q "^qwen2.5-coder:7b$" && [ "$MODEL" != "qwen2.5-coder:7b" ]; then
  echo "[sylvie-worker] removing smaller model to stay inside the 15 GB space"
  ollama rm qwen2.5-coder:7b || true
fi

if ! curl -fsS -m 2 http://127.0.0.1:11434/api/tags >/dev/null 2>&1; then
  echo "[sylvie-worker] starting ollama serve"
  nohup env OLLAMA_HOST=0.0.0.0:11434 OLLAMA_KEEP_ALIVE=30m OLLAMA_NUM_PARALLEL=1 ollama serve >/tmp/ollama.log 2>&1 &
  for i in $(seq 1 45); do
    curl -fsS -m 2 http://127.0.0.1:11434/api/tags >/dev/null 2>&1 && break
    sleep 2
  done
fi

if ! ollama list 2>/dev/null | awk '{print $1}' | grep -q "^${MODEL}$"; then
  echo "[sylvie-worker] pulling model $MODEL"
  ollama pull "$MODEL"
fi

# Warm up so the first real prompt is quick.
echo "[sylvie-worker] warming up"
curl -s -m 300 http://127.0.0.1:11434/v1/chat/completions \
  -H 'content-type: application/json' \
  -d "{\"model\":\"$MODEL\",\"messages\":[{\"role\":\"user\",\"content\":\"ping\"}],\"max_tokens\":1}" >/dev/null || true
echo "[sylvie-worker] $(date) ready on port 11434"
