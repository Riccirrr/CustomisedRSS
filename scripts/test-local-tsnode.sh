#!/usr/bin/env bash
set -euo pipefail

PNPM_VERSION="${PNPM_VERSION:-9.12.3}"
APP_PORT="${APP_PORT:-1200}"
DEFAULT_REG="https://registry.npmjs.org/"
FALLBACK_REG="${FALLBACK_REG:-https://registry.npmmirror.com/}"
LOG_FILE="${LOG_FILE:-server.log}"

echo "==> Pre-accept GitHub host key"
mkdir -p ~/.ssh
ssh-keygen -R github.com >/dev/null 2>&1 || true
ssh-keyscan -t ed25519 github.com >> ~/.ssh/known_hosts 2>/dev/null || true
export GIT_SSH_COMMAND='ssh -o StrictHostKeyChecking=accept-new'

echo "==> Ensure packageManager = pnpm@${PNPM_VERSION}"
node - <<'EOF'
const fs=require('fs');const p=JSON.parse(fs.readFileSync('package.json','utf8'));
const want=process.env.PNPM_VERSION||'9.12.3', target=`pnpm@${want}`;
if(p.packageManager!==target){p.packageManager=target;fs.writeFileSync('package.json',JSON.stringify(p,null,2)+'\n');console.log('[patched] packageManager -> '+target)}
else console.log('[ok] packageManager already '+target)
EOF

echo "==> Prepare pnpm"
corepack enable pnpm >/dev/null 2>&1 || true
corepack prepare "pnpm@${PNPM_VERSION}" --activate

echo "==> Install deps (with registry fallback)"
if [ -z "${NPM_REGISTRY:-}" ]; then
  if curl -sS --connect-timeout 5 -I "$DEFAULT_REG" >/dev/null; then
    NPM_REGISTRY="$DEFAULT_REG"; echo "[ok] npm registry reachable: $NPM_REGISTRY"
  else
    NPM_REGISTRY="$FALLBACK_REG"; echo "[warn] npmjs unreachable, switch to mirror: $NPM_REGISTRY"
  fi
fi
export npm_config_registry="$NPM_REGISTRY"
export npm_config_fetch_retries=8
export npm_config_fetch_retry_factor=2
export npm_config_fetch_retry_mintimeout=2000
export npm_config_fetch_retry_maxtimeout=120000
export npm_config_timeout=180000
export NODE_OPTIONS="--dns-result-order=ipv4first ${NODE_OPTIONS:-}"
pnpm config set registry "$NPM_REGISTRY" >/dev/null

# 确保运行期依赖到 ts-node / tsconfig-paths（允许放在 devDeps）
pnpm add -D ts-node tsconfig-paths typescript @types/node@22 >/dev/null 2>&1 || true

pnpm install --frozen-lockfile=false

# 浏览器探测（可手工覆盖 CHROMIUM_EXECUTABLE_PATH）
if [ -z "${CHROMIUM_EXECUTABLE_PATH:-}" ]; then
  for CAND in chromium chromium-browser google-chrome google-chrome-stable \
              "/Applications/Chromium.app/Contents/MacOS/Chromium" \
              "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"; do
    if command -v "$CAND" >/dev/null 2>&1; then CHROMIUM_EXECUTABLE_PATH="$(command -v "$CAND")"; break; fi
    [ -x "$CAND" ] && CHROMIUM_EXECUTABLE_PATH="$CAND" && break
  done
fi
export CHROMIUM_EXECUTABLE_PATH="${CHROMIUM_EXECUTABLE_PATH:-}"
export PUPPETEER_EXECUTABLE_PATH="$CHROMIUM_EXECUTABLE_PATH"
echo "==> Browser: ${CHROMIUM_EXECUTABLE_PATH:-<not found>}"

echo "==> Start server (ts-node ESM + tsconfig-paths) -> ${LOG_FILE}"
: > "$LOG_FILE"

# 让 ts-node 只转译，不做类型检查；指定 tsconfig
export TS_NODE_TRANSPILE_ONLY=1
export TS_NODE_PROJECT=${TS_NODE_PROJECT:-tsconfig.json}
export NODE_ENV=development
export DISABLE_DIRECTORY_IMPORT=1

# 使用 tsx 替代 ts-node + tsconfig-paths (tsx 内置支持 tsconfig paths)
(npx tsx lib/index.ts) >"$LOG_FILE" 2>&1 &

APP_PID=$!
trap 'kill -9 $APP_PID >/dev/null 2>&1 || true' EXIT

sleep 1
if ! ps -p $APP_PID >/dev/null 2>&1; then
  echo "==> Server exited immediately. Last 200 lines:"
  tail -n 200 "$LOG_FILE" || true
  exit 1
fi

echo -n "==> Waiting for http://localhost:${APP_PORT} "
for i in {1..90}; do
  if curl -fsS -o /dev/null "http://localhost:${APP_PORT}/"; then echo "OK"; break; fi
  printf "."; sleep 1
  if ! ps -p $APP_PID >/dev/null 2>&1; then
    echo " FAILED (process exited)"; tail -n 200 "$LOG_FILE" || true; exit 1
  fi
  [ "$i" -eq 90 ] && echo " FAILED (timeout)" && tail -n 200 "$LOG_FILE" && exit 1
done

echo "==> Smoke: GET /"
curl -fsS -I "http://localhost:${APP_PORT}/" | head -n 1

echo "==> Tailing live logs (Ctrl+C 结束)"
tail -f "$LOG_FILE"
