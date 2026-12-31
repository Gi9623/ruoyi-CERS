#!/usr/bin/env bash
# Build, smoke-test, deploy and roll back ruoyi-CERS on the Aliyun ECS host.
set -euo pipefail

if [ "$(id -u)" != "0" ]; then
  # GitHub Actions runner runs as the unprivileged "gha" user; re-exec as root.
  exec sudo -n bash "$0" "$@"
fi

APP_ROOT=/opt/ruoyi
ENV_FILE="$APP_ROOT/env"
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
JAVA_HOME=/usr/lib/jvm/java-1.8.0-openjdk
export JAVA_HOME
# /opt/node16 and /opt/maven388 are installed by deploy/ecs-bootstrap.sh:
# - webpack 4 / Vue CLI 4 does not build on the ECS default Node 20;
# - the distro Maven 3.6.2 crashes on Java 8 (NoSuchMethodError ByteBuffer.mark),
#   while Maven 3.8.8 runs on the same JDK 8.
export PATH="/opt/maven388/bin:/opt/node16/bin:$JAVA_HOME/bin:$PATH"
command -v mvn
mvn -v | head -n 3 || true
export MAVEN_OPTS="-Xmx512m"

set -a
# shellcheck disable=SC1090
. "$ENV_FILE"
set +a

cd "$REPO_ROOT"
echo "=== [ruoyi-CERS] building backend $(date -Is) ==="
mvn -B clean package

JAR="$(ls -1 ruoyi-admin/target/ruoyi-admin*.jar | head -n 1)"
test -f "$JAR"

echo "=== [ruoyi-CERS] building frontend $(date -Is) ==="
cd ruoyi-ui
npm install --no-audit --no-fund --legacy-peer-deps --prefer-offline
NODE_OPTIONS="--max-old-space-size=768" npm run build:prod
test -f dist/index.html

cd "$REPO_ROOT"
mkdir -p "$APP_ROOT/app" "$APP_ROOT/web" "$RUOYI_PROFILE"
rm -rf "$APP_ROOT/releases/prev"
mkdir -p "$APP_ROOT/releases/prev/web"
cp "$APP_ROOT/app/ruoyi-admin.jar" "$APP_ROOT/releases/prev/" 2>/dev/null || true
if [ -f "$APP_ROOT/web/index.html" ]; then
  cp -a "$APP_ROOT/web/." "$APP_ROOT/releases/prev/web/"
fi

echo "=== [ruoyi-CERS] deploying artifacts $(date -Is) ==="
install -m 644 "$JAR" "$APP_ROOT/app/ruoyi-admin.jar.new"
mv -f "$APP_ROOT/app/ruoyi-admin.jar.new" "$APP_ROOT/app/ruoyi-admin.jar"
rm -rf "$APP_ROOT/web.new"
cp -a ruoyi-ui/dist "$APP_ROOT/web.new"
rm -rf "$APP_ROOT/web"
mv "$APP_ROOT/web.new" "$APP_ROOT/web"

systemctl restart ruoyi-cers
systemctl enable ruoyi-cers >/dev/null

echo "=== [ruoyi-CERS] smoke tests $(date -Is) ==="
healthy=0
for i in $(seq 1 60); do
  code="$(curl -s -o /tmp/ruoyi-health.json -w '%{http_code}' http://127.0.0.1:8081/captchaImage || true)"
  if [ "$code" = "200" ] && grep -q '"code":200' /tmp/ruoyi-health.json; then
    healthy=1
    break
  fi
  sleep 2
done

if [ "$healthy" != "1" ]; then
  echo "BACKEND HEALTH CHECK FAILED"
  journalctl -u ruoyi-cers -n 100 --no-pager || true
  if [ -f "$APP_ROOT/releases/prev/ruoyi-admin.jar" ]; then
    echo "rolling back to previous release"
    cp -f "$APP_ROOT/releases/prev/ruoyi-admin.jar" "$APP_ROOT/app/ruoyi-admin.jar"
    if [ -f "$APP_ROOT/releases/prev/web/index.html" ]; then
      rm -rf "$APP_ROOT/web"
      cp -a "$APP_ROOT/releases/prev/web" "$APP_ROOT/web"
    fi
    systemctl restart ruoyi-cers || true
  fi
  exit 1
fi

# Save responses to files first: with `set -o pipefail`, `curl | grep -q`
# fails with curl exit 23 (SIGPIPE) as soon as grep finds a match and exits.
# The production index.html is minified: `id=app` (quotes stripped), so accept
# both `id=app` and `id="app"`.
curl -fsS http://127.0.0.1/ -o /tmp/ruoyi-home.html
grep -qE 'id="?app' /tmp/ruoyi-home.html
curl -fsS http://127.0.0.1/prod-api/captchaImage -o /tmp/ruoyi-captcha.json
grep -q '"code":200' /tmp/ruoyi-captcha.json
echo "=== [ruoyi-CERS] deployment and smoke tests passed $(date -Is) ==="
