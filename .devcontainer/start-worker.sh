#!/usr/bin/env bash
# Sylvie Codespace coder worker: installs Ollama, pulls the coding model, serves OpenAI API on 11434,
# opens a public Cloudflare tunnel and publishes its URL in worker-url.txt.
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

# Remove a smaller model if an old default was left in the home folder.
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

# Public tunnel so local Sylvie can reach the model without a GitHub login.
CF=/tmp/cloudflared
if [ ! -x "$CF" ]; then
  echo "[sylvie-worker] downloading cloudflared"
  curl -fsSL -o "$CF" https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64 || true
  chmod +x "$CF" 2>/dev/null || true
fi
pkill -f "cloudflared tunnel --url http://127.0.0.1:11434" 2>/dev/null || true
if [ -x "$CF" ]; then
  nohup "$CF" tunnel --url http://127.0.0.1:11434 --no-autoupdate >/tmp/cloudflared.log 2>&1 &
  TUNNEL=""
  for i in $(seq 1 40); do
    TUNNEL=$(grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' /tmp/cloudflared.log | head -1)
    [ -n "$TUNNEL" ] && break
    sleep 2
  done
  if [ -n "$TUNNEL" ]; then
    WORKER_URL="$TUNNEL/v1"
    echo "[sylvie-worker] tunnel ready: $WORKER_URL"
    if command -v python3 >/dev/null 2>&1; then
      export WORKER_URL
      python3 - <<'PY'
import os, json, base64, urllib.request
repo = os.environ.get('GITHUB_REPOSITORY', 'steveandrew-rouse/sylvie-codespace-worker')
token = os.environ.get('GITHUB_TOKEN', '') or os.environ.get('GH_TOKEN', '')
url = os.environ.get('WORKER_URL', '')
if token and url:
    api = 'https://api.github.com/repos/' + repo + '/contents/worker-url.txt'
    headers = {'Authorization': 'Bearer ' + token, 'Accept': 'application/vnd.github+json', 'User-Agent': 'sylvie-worker'}
    sha = None
    try:
        req = urllib.request.Request(api, headers=headers)
        with urllib.request.urlopen(req, timeout=20) as r:
            sha = json.load(r).get('sha')
    except Exception:
        pass
    body = {'message': 'Update worker tunnel URL', 'content': base64.b64encode((url + '\n').encode()).decode()}
    if sha:
        body['sha'] = sha
    try:
        req = urllib.request.Request(api, data=json.dumps(body).encode(), headers=dict(headers, **{'Content-Type': 'application/json'}), method='PUT')
        with urllib.request.urlopen(req, timeout=20) as r:
            print('[sylvie-worker] published URL', r.status)
    except Exception as e:
        print('[sylvie-worker] publish failed', e)
else:
    print('[sylvie-worker] no GITHUB_TOKEN, URL not published')
PY
    else
      echo "[sylvie-worker] python3 missing; URL not published"
    fi
  else
    echo "[sylvie-worker] tunnel URL not found in cloudflared log"
  fi
else
  echo "[sylvie-worker] cloudflared is not available"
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
