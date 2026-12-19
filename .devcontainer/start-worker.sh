#!/usr/bin/env bash
# Sylvie Codespace coder worker: Ollama + Qwen coder model + Rust worker + public Cloudflare tunnel.
set -u
MODEL="${SYLVIE_CODER_MODEL:-qwen2.5-coder:7b}"
export GITHUB_REPOSITORY="${GITHUB_REPOSITORY:-steveandrew-rouse/sylvie-codespace-worker}"
LOG="/tmp/sylvie-worker.log"
STATUS="/tmp/sylvie-status.log"
: >"$STATUS"
exec >>"$LOG" 2>&1

cd "$(dirname "$0")/.." 2>/dev/null || true
if [ -d .git ]; then
  git fetch --quiet origin main 2>/dev/null && git checkout --quiet main 2>/dev/null && git reset --hard --quiet origin/main 2>/dev/null || true
fi

cat > /tmp/publish.py <<'PY'
import os, sys, json, base64, urllib.request
path, text = sys.argv[1], sys.argv[2]
repo = os.environ.get('GITHUB_REPOSITORY', 'steveandrew-rouse/sylvie-codespace-worker')
token = os.environ.get('GITHUB_TOKEN', '') or os.environ.get('GH_TOKEN', '')
if not token:
    print('no token')
    sys.exit(0)
api = 'https://api.github.com/repos/' + repo + '/contents/' + path
headers = {'Authorization': 'Bearer ' + token, 'Accept': 'application/vnd.github+json', 'User-Agent': 'sylvie-worker'}
sha = None
try:
    req = urllib.request.Request(api, headers=headers)
    with urllib.request.urlopen(req, timeout=20) as r:
        sha = json.load(r).get('sha')
except Exception:
    pass
body = {'message': 'Update ' + path, 'content': base64.b64encode((text.rstrip() + '\n').encode()).decode()}
if sha:
    body['sha'] = sha
try:
    req = urllib.request.Request(api, data=json.dumps(body).encode(), headers=dict(headers, **{'Content-Type': 'application/json'}), method='PUT')
    with urllib.request.urlopen(req, timeout=20) as r:
        print('published', path, r.status)
except Exception as e:
    print('publish failed', path, e)
PY

say() {
  local line="[sylvie-worker] $(date -u +%H:%M:%S) $*"
  echo "$line"
  echo "$line" >>"$STATUS"
  if command -v python3 >/dev/null 2>&1; then
    python3 /tmp/publish.py worker-status.txt "$(tail -25 "$STATUS")" >>"$LOG" 2>&1 || true
  fi
}

say "starting worker with model $MODEL"
if ! command -v curl >/dev/null 2>&1; then
  sudo apt-get update -y && sudo apt-get install -y curl ca-certificates
fi
export PATH="$HOME/.local/bin:$PATH"
if ! command -v ollama >/dev/null 2>&1; then
  say "installing zstd and Ollama"
  if ! command -v zstd >/dev/null 2>&1; then
    sudo apt-get update -y && sudo apt-get install -y zstd
  fi
  curl -fL --retry 3 -o /tmp/ollama.tar.zst https://ollama.com/download/ollama-linux-amd64.tar.zst || say "ollama download failed"
  mkdir -p "$HOME/.local"
  tar --zstd -C "$HOME/.local" -xf /tmp/ollama.tar.zst || say "ollama extract failed"
  rm -f /tmp/ollama.tar.zst
  export PATH="$HOME/.local/bin:$PATH"
fi
if ! command -v ollama >/dev/null 2>&1; then
  say "Ollama install failed"
  exit 1
fi

if ! curl -fsS -m 2 http://127.0.0.1:11434/api/tags >/dev/null 2>&1; then
  say "starting ollama serve"
  setsid env OLLAMA_HOST=0.0.0.0:11434 OLLAMA_KEEP_ALIVE=30m OLLAMA_NUM_PARALLEL=1 ollama serve </dev/null >/tmp/ollama.log 2>&1 &
  READY=0
  for i in $(seq 1 45); do
    if curl -fsS -m 2 http://127.0.0.1:11434/api/tags >/dev/null 2>&1; then READY=1; break; fi
    sleep 2
  done
  if [ "$READY" != "1" ]; then
    say "ollama did not start: $(tail -6 /tmp/ollama.log | tr '\n' ' ' | cut -c1-300)"
    exit 1
  fi
fi
say "ollama is listening on 11434"

# ---- Rust worker (std-only, built from worker-rs/) ----
if [ -f "$HOME/.cargo/env" ]; then . "$HOME/.cargo/env"; fi
if ! command -v cargo >/dev/null 2>&1; then
  say "installing Rust toolchain with rustup"
  curl -fsSL https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain stable >>"$LOG" 2>&1 || say "rustup install failed"
  [ -f "$HOME/.cargo/env" ] && . "$HOME/.cargo/env"
fi
RUST_OK=0
if command -v cargo >/dev/null 2>&1 && [ -f worker-rs/Cargo.toml ]; then
  say "building Rust worker"
  if cargo build --release --manifest-path worker-rs/Cargo.toml >>"$LOG" 2>&1; then
    RUST_OK=1
  else
    say "Rust build failed, see log"
  fi
fi
TARGET_PORT=11434
pkill -f "target/release/sylvie-worker" 2>/dev/null || true
if [ "$RUST_OK" = "1" ] && [ -x worker-rs/target/release/sylvie-worker ]; then
  say "starting Rust worker on 127.0.0.1:8642"
  setsid env OLLAMA_URL=http://127.0.0.1:11434 SYLVIE_WORKER_PORT=8642 ./worker-rs/target/release/sylvie-worker </dev/null >>"$LOG" 2>&1 &
  UP=0
  for i in $(seq 1 20); do
    if curl -fsS -m 2 http://127.0.0.1:8642/health >/dev/null 2>&1; then UP=1; break; fi
    sleep 1
  done
  if [ "$UP" = "1" ]; then
    TARGET_PORT=8642
    say "Rust worker is listening on 8642"
  else
    say "Rust worker did not answer, using Ollama port 11434 directly"
  fi
else
  say "Rust worker is not available, using Ollama port 11434 directly"
fi
ENGINE="ollama"
[ "$TARGET_PORT" = "8642" ] && ENGINE="rust"

CF=/tmp/cloudflared
if [ ! -x "$CF" ]; then
  say "downloading cloudflared"
  curl -fL --retry 3 -o "$CF" https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64 || true
  chmod +x "$CF" 2>/dev/null || true
fi
if [ ! -x "$CF" ]; then
  say "cloudflared missing"
  exit 1
fi
pkill -f "cloudflared tunnel" 2>/dev/null || true
setsid "$CF" tunnel --url "http://127.0.0.1:$TARGET_PORT" --no-autoupdate --protocol http2 </dev/null >/tmp/cloudflared.log 2>&1 &
TUNNEL=""
for i in $(seq 1 40); do
  TUNNEL=$(grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' /tmp/cloudflared.log | head -1)
  [ -n "$TUNNEL" ] && break
  sleep 2
done
if [ -z "$TUNNEL" ]; then
  say "tunnel URL not found: $(tail -6 /tmp/cloudflared.log | tr '\n' ' ' | cut -c1-300)"
  exit 1
fi
WORKER_URL="$TUNNEL/v1"
python3 /tmp/publish.py worker-url.txt "$WORKER_URL" >>"$LOG" 2>&1 || true
say "worker URL live at $WORKER_URL (engine=$ENGINE port=$TARGET_PORT)"

if ! ollama list 2>/dev/null | awk '{print $1}' | grep -q "^${MODEL}$"; then
  say "pulling model $MODEL (this can take a few minutes)"
  ollama pull "$MODEL" >>"$LOG" 2>&1 || say "model pull failed"
fi
say "warming up model $MODEL"
curl -s -m 300 "http://127.0.0.1:$TARGET_PORT/v1/chat/completions" \
  -H 'content-type: application/json' \
  -d "{\"model\":\"$MODEL\",\"messages\":[{\"role\":\"user\",\"content\":\"ping\"}],\"max_tokens\":1}" >/dev/null || true
say "READY model=$MODEL url=$WORKER_URL engine=$ENGINE port=$TARGET_PORT"
