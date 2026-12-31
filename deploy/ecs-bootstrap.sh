#!/usr/bin/env bash
# ecs-bootstrap.sh — runs as root ON the ECS host (via Aliyun Cloud Assistant).
# One-shot, idempotent: Node 16, ruoyi systemd unit, nginx site, both deploys,
# GitHub Actions self-hosted runners. Runner tokens are passed via env only.
# NOTE: Cloud Assistant runs this with /bin/sh (dash-like); keep it POSIX and
# let Cloud Assistant capture stdout instead of using bash process substitution.
set -u
echo "=== ecs-bootstrap start $(date -Is) ==="

export JAVA_HOME=/usr/lib/jvm/java-1.8.0-openjdk
export PATH="/opt/node16/bin:${JAVA_HOME}/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export MAVEN_OPTS="-Xmx512m"

RUNNER_TOKEN_RUOYI="${RUNNER_TOKEN_RUOYI:-}"
RUNNER_TOKEN_GAOKAO="${RUNNER_TOKEN_GAOKAO:-}"
MIRROR_PREFIXES="https://ghproxy.net/https://github.com/Gi9623 https://gh-proxy.com/https://github.com/Gi9623 https://github.com/Gi9623"
MARKS=""
mark() { MARKS="${MARKS} $1=$2"; echo "## $1=$2"; }

# ---- 1. Node 16 (webpack 4 needs OpenSSL 1.1) --------------------------------
if [ -x /opt/node16/bin/node ]; then mark node16 ready; else
  node_ok=0
  for u in \
    "https://registry.npmmirror.com/-/binary/node/v16.20.2/node-v16.20.2-linux-x64.tar.gz" \
    "https://cdn.npmmirror.com/binaries/node/v16.20.2/node-v16.20.2-linux-x64.tar.gz" ; do
    if curl -fsSL --max-time 180 -o /tmp/node16.tar.gz "$u" && tar -tzf /tmp/node16.tar.gz >/dev/null 2>&1; then
      rm -rf /opt/node16 /opt/node-v16.20.2-linux-x64
      if tar -xzf /tmp/node16.tar.gz -C /opt && mv /opt/node-v16.20.2-linux-x64 /opt/node16; then node_ok=1; break; fi
    fi
  done
  if [ "$node_ok" = 1 ]; then mark node16 ready; else mark node16 FAIL; fi
fi

# ---- 1b. Portable Maven 3.8.8 (distro Maven crashes on Java 8) ----------------
if [ -x /opt/maven388/bin/mvn ]; then mark maven ready; else
  mvn_ok=0
  for u in \
    "https://maven.aliyun.com/repository/public/org/apache/maven/apache-maven/3.8.8/apache-maven-3.8.8-bin.tar.gz" \
    "https://archive.apache.org/dist/maven/maven-3/3.8.8/binaries/apache-maven-3.8.8-bin.tar.gz" ; do
    if curl -fsSL --max-time 240 -o /tmp/maven388.tar.gz "$u" && tar -tzf /tmp/maven388.tar.gz >/dev/null 2>&1; then
      rm -rf /opt/maven388 /opt/apache-maven-3.8.8
      if tar -xzf /tmp/maven388.tar.gz -C /opt && mv /opt/apache-maven-3.8.8 /opt/maven388; then mvn_ok=1; break; fi
    fi
  done
  if [ "$mvn_ok" = 1 ]; then mark maven ready; else mark maven FAIL; fi
fi

# ---- 2. ruoyi-cers systemd unit ---------------------------------------------
cat > /etc/systemd/system/ruoyi-cers.service <<'UNIT'
[Unit]
Description=RuoYi-CERS backend (Spring Boot)
After=network.target mysqld.service redis.service
Wants=mysqld.service redis.service

[Service]
Type=simple
WorkingDirectory=/opt/ruoyi/app
EnvironmentFile=/opt/ruoyi/env
ExecStart=/usr/lib/jvm/java-1.8.0-openjdk/bin/java -Xms256m -Xmx512m -jar /opt/ruoyi/app/ruoyi-admin.jar
Restart=on-failure
RestartSec=5
SuccessExitStatus=143

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
mkdir -p /opt/ruoyi/app /opt/ruoyi/web /opt/ruoyi/uploadPath /opt/gaokao-advisor-public /opt/src /opt/backups
mark systemd written

# ---- 3. nginx site ------------------------------------------------------------
if [ -f /etc/nginx/nginx.conf ] && [ ! -f /opt/backups/nginx.conf.orig ]; then cp /etc/nginx/nginx.conf /opt/backups/nginx.conf.orig; fi
if command -v getenforce >/dev/null 2>&1 && [ "$(getenforce 2>/dev/null)" = "Enforcing" ]; then setenforce 0 || true; fi
cat > /etc/nginx/nginx.conf <<'NGINX'
worker_processes auto;
error_log /var/log/nginx/error.log warn;
pid /run/nginx.pid;

events { worker_connections 1024; }

http {
  include /etc/nginx/mime.types;
  default_type application/octet-stream;
  log_format main '$remote_addr - $remote_user [$time_local] "$request" $status $body_bytes_sent "$http_referer" "$http_user_agent" "$http_x_forwarded_for"';
  access_log /var/log/nginx/access.log main;
  sendfile on;
  tcp_nopush on;
  keepalive_timeout 65;
  server_tokens off;
  client_max_body_size 50m;
  gzip on;
  gzip_min_length 1k;
  gzip_types text/plain text/css application/json application/javascript application/xml image/svg+xml;

  server {
    listen 80 default_server;
    server_name _;
    root /opt/ruoyi/web;
    index index.html;

    location / { try_files $uri $uri/ /index.html; }

    location /prod-api/ {
      proxy_pass http://127.0.0.1:8081/;
      proxy_http_version 1.1;
      proxy_set_header Host $host;
      proxy_set_header X-Real-IP $remote_addr;
      proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
      proxy_set_header X-Forwarded-Proto $scheme;
      proxy_set_header Upgrade $http_upgrade;
      proxy_set_header Connection "upgrade";
      proxy_read_timeout 300s;
      proxy_send_timeout 300s;
      client_max_body_size 50m;
    }

    location = /gaokao-advisor { return 301 /gaokao-advisor/; }
    location /gaokao-advisor/ {
      alias /opt/gaokao-advisor-public/;
      index index.html;
    }
  }
}
NGINX
if nginx -t 2>/tmp/nginx-test.log; then
  systemctl enable nginx >/dev/null 2>&1 || true
  if systemctl is-active --quiet nginx; then systemctl reload nginx; else systemctl restart nginx; fi
  mark nginx ok
else
  mark nginx FAIL; tail -n 15 /tmp/nginx-test.log
fi

# ---- 4. fetch user's GitHub repos (mirror fallbacks) --------------------------
fetch_repo() {
  dir="$1"; name="$2"; u; ok=0
  mkdir -p "$(dirname "$dir")"
  if [ -d "$dir/.git" ]; then
    cd "$dir" || return 1
    for u in $MIRROR_PREFIXES; do
      git remote set-url origin "$u/$name.git"
      if timeout 150 git fetch --depth 1 origin main >/dev/null 2>&1; then ok=1; break; fi
    done
    if [ "$ok" = 1 ] && git checkout -B main FETCH_HEAD >/dev/null 2>&1 && git reset --hard FETCH_HEAD >/dev/null 2>&1; then return 0; fi
    rm -rf "$dir"
  fi
  ok=0
  for u in $MIRROR_PREFIXES; do
    if timeout 180 git clone --depth 1 "$u/$name.git" "$dir" >/dev/null 2>&1; then ok=1; break; fi
  done
  if [ "$ok" = 1 ]; then cd "$dir" && git branch -M main >/dev/null 2>&1 && return 0; fi
  return 1
}
if fetch_repo /opt/src/ruoyi-CERS ruoyi-CERS; then mark fetch_ruoyi ok; else mark fetch_ruoyi FAIL; fi
if fetch_repo /opt/src/gaokao-advisor gaokao-advisor; then mark fetch_gaokao ok; else mark fetch_gaokao FAIL; fi

# ---- 5. ruoyi-CERS build + deploy + smoke -------------------------------------
if [ -f /opt/src/ruoyi-CERS/deploy/ecs-deploy.sh ]; then
  if bash /opt/src/ruoyi-CERS/deploy/ecs-deploy.sh > /var/log/ruoyi-deploy.log 2>&1; then mark ruoyi_deploy PASS
  else mark ruoyi_deploy FAIL; tail -n 30 /var/log/ruoyi-deploy.log; fi
else mark ruoyi_deploy SKIP; fi

# ---- 6. gaokao-advisor tests + static deploy ----------------------------------
if [ -f /opt/src/gaokao-advisor/deploy/deploy.sh ]; then
  if bash /opt/src/gaokao-advisor/deploy/deploy.sh > /var/log/gaokao-deploy.log 2>&1; then mark gaokao_deploy PASS
  else mark gaokao_deploy FAIL; tail -n 20 /var/log/gaokao-deploy.log; fi
else mark gaokao_deploy SKIP; fi

# ---- 7. GitHub Actions self-hosted runners ------------------------------------
id gha >/dev/null 2>&1 || useradd -m -s /bin/bash gha
echo 'gha ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/gha
chmod 440 /etc/sudoers.d/gha
if visudo -cf /etc/sudoers.d/gha >/dev/null 2>&1; then mark sudoers ok; else mark sudoers FAIL; fi

RUNNER_VER="2.339.1"
get_runner() {
  rdir="$1"; asset="actions-runner-linux-x64-${RUNNER_VER}.tar.gz"; ok=0
  mkdir -p "$rdir"; cd "$rdir" || return 1
  if [ -x bin/Runner.Listener ] && [ "$(cat .runner-ver 2>/dev/null)" = "$RUNNER_VER" ]; then return 0; fi
  for u in \
    "https://gh-proxy.com/https://github.com/actions/runner/releases/download/v${RUNNER_VER}/${asset}" \
    "https://ghproxy.net/https://github.com/actions/runner/releases/download/v${RUNNER_VER}/${asset}" \
    "https://github.com/actions/runner/releases/download/v${RUNNER_VER}/${asset}"; do
    rm -f /tmp/runner.tar.gz
    if curl -fsSL --max-time 240 -o /tmp/runner.tar.gz "$u" && tar -tzf /tmp/runner.tar.gz >/dev/null 2>&1; then ok=1; break; fi
  done
  [ "$ok" = 1 ] || return 1
  tar -xzf /tmp/runner.tar.gz -C "$rdir" && echo "$RUNNER_VER" > .runner-ver
}
install_runner() {
  rdir="$1"; repo="$2"; labels="$3"; token="$4"; rname="$5"; short="${labels%%-*}"
  if systemctl is-active --quiet "actions.runner.Gi9623-${repo}.${rname}.service"; then mark "runner_$short" ACTIVE_SKIP; return 0; fi
  if [ -z "$token" ]; then mark "runner_$short" NO_TOKEN; return 0; fi
  if ! get_runner "$rdir"; then mark "runner_$short" DOWNLOAD_FAIL; return 0; fi
  cd "$rdir" || return 0
  chown -R gha:gha "$rdir"
  if ! runuser -u gha -- ./config.sh --unattended --url "https://github.com/Gi9623/$repo" --token "$token" --name "$rname" --labels "ecs,$labels" --work _work --replace > /tmp/runner-config.log 2>&1; then
    mark "runner_$short" CONFIG_FAIL; tail -n 8 /tmp/runner-config.log; return 0
  fi
  ./svc.sh install gha > /tmp/runner-svc.log 2>&1 && ./svc.sh start >> /tmp/runner-svc.log 2>&1
  sleep 3
  if systemctl is-active --quiet "actions.runner.Gi9623-${repo}.${rname}.service"; then mark "runner_$short" ACTIVE
  else mark "runner_$short" NOT_ACTIVE; tail -n 8 /tmp/runner-svc.log; fi
}
install_runner /opt/actions-runner-ruoyi ruoyi-CERS ruoyi-cers "$RUNNER_TOKEN_RUOYI" ecs-ruoyi-cers
install_runner /opt/actions-runner-gaokao gaokao-advisor gaokao-advisor "$RUNNER_TOKEN_GAOKAO" ecs-gaokao-advisor

# ---- 8. final public checks -----------------------------------------------------
for p in / /prod-api/captchaImage /gaokao-advisor/; do
  code="$(curl -s -o /tmp/chk.out -w '%{http_code}' --max-time 10 "http://127.0.0.1$p" || true)"
  mark "check$p" "$code"
done
echo "=== SUMMARY:${MARKS} ==="
echo "=== ecs-bootstrap end $(date -Is) ==="
