#!/usr/bin/env bash
# Boot script for running this fork on a RunPod CPU pod (node:24 image).
# Builds from source on first boot, then serves daemon + web UI on port 7456.
# Optional env: OD_API_TOKEN (enables a login gate), OD_REPO_URL, OD_REPO_REF.
# Without OD_API_TOKEN the instance is open to anyone who has the URL.
set -euo pipefail

REPO_URL="${OD_REPO_URL:-https://github.com/devitsbeka/canvas}"
REPO_REF="${OD_REPO_REF:-main}"
ROOT=/workspace
SRC="$ROOT/src"
LOG="$ROOT/status/build.log"
mkdir -p "$ROOT/status" "$ROOT/home" "$ROOT/od-data"

# While building, serve the build log on 7456 so progress is visible.
( cd "$ROOT/status" && exec python3 -m http.server 7456 >/dev/null 2>&1 ) &
LOG_SERVER=$!

{
  echo "== $(date -u) boot"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq git python3 make g++ poppler-utils tini procps >/dev/null

  if [ ! -d "$SRC/.git" ]; then
    git clone "$REPO_URL" "$SRC"
  fi
  cd "$SRC"
  git fetch --quiet origin
  git checkout --quiet "$REPO_REF"
  git pull --quiet --ff-only origin "$REPO_REF" 2>/dev/null || true
  echo "== commit $(git rev-parse HEAD)"

  SHA="$(git rev-parse HEAD)"
  if [ -f "$ROOT/status/built-$SHA" ] && command -v opencode >/dev/null; then
    echo "== already built $SHA, skipping build"
  else
    corepack enable
    corepack prepare pnpm@10.33.2 --activate
    CI=true pnpm install --frozen-lockfile
    pnpm --filter @open-design/daemon build
    pnpm --filter @open-design/web build

    # Agent CLIs the daemon can drive (opencode powers BYOK with any API key).
    npm install -g --silent opencode-ai @anthropic-ai/claude-code @openai/codex
    touch "$ROOT/status/built-$SHA"
    echo "== build done $(date -u)"
  fi
} >>"$LOG" 2>&1 || { echo "== BUILD FAILED" >>"$LOG"; wait $LOG_SERVER; exit 1; }

kill "$LOG_SERVER" 2>/dev/null || true
pkill -f "http.server 7456" 2>/dev/null || true
sleep 2

chown -R node:node "$ROOT/home" "$ROOT/od-data" "$SRC"

export HOME="$ROOT/home"
export NODE_ENV=production
export OD_BIND_HOST=0.0.0.0
export OD_PORT=7456
export OD_WEB_PORT=7456
if [ -z "${OD_API_TOKEN:-}" ]; then
  export OD_DISABLE_API_AUTH=1
fi
export OD_DATA_DIR="$ROOT/od-data"
export OD_ALLOWED_ORIGINS="https://${RUNPOD_POD_ID}-7456.proxy.runpod.net${OD_EXTRA_ORIGINS:+,$OD_EXTRA_ORIGINS}"

# Record a "Don't share" telemetry decision so no usage data or conversation
# content is sent anywhere and the consent prompt never appears.
runuser -u node --preserve-environment -- node -e '
const fs=require("fs"),p=process.env.OD_DATA_DIR+"/app-config.json";
let c={};try{c=JSON.parse(fs.readFileSync(p,"utf8"))}catch{}
c.telemetry={metrics:false,content:false,artifactManifest:false};
c.installationId=null;
if(c.privacyDecisionAt==null)c.privacyDecisionAt=Date.now();
fs.writeFileSync(p,JSON.stringify(c,null,2));'

cd "$SRC"
exec tini -- runuser -u node --preserve-environment -- node apps/daemon/dist/cli.js --no-open
