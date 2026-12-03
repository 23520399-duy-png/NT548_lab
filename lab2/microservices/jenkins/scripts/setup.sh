#!/usr/bin/env bash
###############################################################################
# Dựng toàn bộ môi trường CI/CD local cho Câu 3 (WSL2 + Docker Desktop):
#   1. Local registry (localhost:5001) + cụm Kubernetes kind "nt548"
#   2. SonarQube + PostgreSQL: đổi mật khẩu admin, sinh token, tạo webhook
#   3. Build image Jenkins và khởi động Jenkins (JCasC tự tạo job pipeline)
#   4. Kiểm tra: Jenkins truy cập được Docker, Kubernetes, SonarQube; job đã có
#
#   cd lab2/microservices/jenkins
#   cp .env.example .env && nano .env      # điền GITHUB_TOKEN, mật khẩu
#   ./scripts/setup.sh                     # chạy lại nhiều lần cũng được
###############################################################################
set -Eeuo pipefail
cd "$(dirname "$0")/.."

trap 'echo "!! Lỗi ở dòng $LINENO: $BASH_COMMAND" >&2' ERR
die()  { echo "!! $*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "Thiếu lệnh '$1' – xem docs/SETUP-WSL.md"; }
need docker; need kind; need kubectl; need curl; need jq

CLUSTER=nt548
REG_NAME=kind-registry
REG_PORT=5001
SQ=http://localhost:9000
JOB=nt548-lab02-microservices

[[ -f .env ]] || die "Chưa có file .env -> cp .env.example .env rồi điền thông tin"
set -a; source .env; set +a
: "${JENKINS_ADMIN_USER:?Thiếu JENKINS_ADMIN_USER trong .env}"
: "${JENKINS_ADMIN_PASSWORD:?Thiếu JENKINS_ADMIN_PASSWORD trong .env}"
: "${SONAR_ADMIN_PASSWORD:?Thiếu SONAR_ADMIN_PASSWORD trong .env}"
[[ -n "${GITHUB_TOKEN:-}" ]] || echo "!! Cảnh báo: GITHUB_TOKEN trống – Jenkins không đọc được repo private"
docker info >/dev/null 2>&1 || die "Không kết nối được Docker – bật Docker Desktop và WSL integration"

set_env() { # set_env KEY VALUE -> ghi/ghi đè vào .env
  if grep -q "^$1=" .env; then sed -i "s|^$1=.*|$1=$2|" .env; else echo "$1=$2" >> .env; fi
}

###############################################################################
echo "===== [1/4] Local registry + kind cluster ====="
if [[ "$(docker inspect -f '{{.State.Running}}' "$REG_NAME" 2>/dev/null || true)" != "true" ]]; then
  docker rm -f "$REG_NAME" >/dev/null 2>&1 || true
  docker run -d --restart=always -p "127.0.0.1:${REG_PORT}:5000" --network bridge \
    --name "$REG_NAME" registry:2 >/dev/null
fi

if ! kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then
  kind create cluster --config kind-config.yaml --wait 120s
fi

# Mỗi node: localhost:5001 -> http://kind-registry:5000
for node in $(kind get nodes --name "$CLUSTER"); do
  docker exec "$node" mkdir -p "/etc/containerd/certs.d/localhost:${REG_PORT}"
  printf '[host."http://%s:5000"]\n' "$REG_NAME" | \
    docker exec -i "$node" cp /dev/stdin "/etc/containerd/certs.d/localhost:${REG_PORT}/hosts.toml"
done

if [[ "$(docker inspect -f '{{json .NetworkSettings.Networks.kind}}' "$REG_NAME")" == "null" ]]; then
  docker network connect kind "$REG_NAME"
fi

kubectl --context "kind-${CLUSTER}" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: ConfigMap
metadata:
  name: local-registry-hosting
  namespace: kube-public
data:
  localRegistryHosting.v1: |
    host: "localhost:${REG_PORT}"
    help: "https://kind.sigs.k8s.io/docs/user/local-registry/"
YAML

# kubeconfig dùng địa chỉ nội bộ (nt548-control-plane:6443) cho Jenkins
kind get kubeconfig --name "$CLUSTER" --internal > kubeconfig
chmod 644 kubeconfig
echo ">> Registry localhost:${REG_PORT} + cụm kind '$CLUSTER' sẵn sàng"

###############################################################################
echo "===== [2/4] SonarQube ====="
docker compose up -d sonar-db sonarqube

echo -n ">> Đợi SonarQube khởi động (2-5 phút)"
status=""
for _ in $(seq 1 100); do
  status="$(curl -s "$SQ/api/system/status" | jq -r .status 2>/dev/null || true)"
  [[ "$status" == "UP" ]] && break
  echo -n "."; sleep 5
done
echo " $status"
[[ "$status" == "UP" ]] || die "SonarQube chưa UP – xem: docker compose logs --tail 50 sonarqube"

# Đăng nhập bằng phiên (cookie + XSRF) như giao diện web. Không dùng Basic Auth
# user/mật khẩu: SonarQube bản mới đã bỏ cách này cho Web API.
JAR="$(mktemp)"
trap 'rm -f "$JAR"' EXIT
sq_login() { # sq_login USER PASS -> 0 nếu đăng nhập được
  rm -f "$JAR"
  [[ "$(curl -s -o /dev/null -w '%{http_code}' -c "$JAR" -X POST "$SQ/api/authentication/login" \
        --data-urlencode "login=$1" --data-urlencode "password=$2")" == "200" ]]
}
xsrf() { awk '$6=="XSRF-TOKEN"{print $7}' "$JAR"; }
sq_post() { # sq_post PATH [curl args...] -> in "BODY\nHTTP_CODE"
  local path="$1"; shift
  curl -s -b "$JAR" -H "X-XSRF-TOKEN: $(xsrf)" -X POST "$SQ$path" "$@" -w $'\n%{http_code}'
}
sq_get() { curl -s -b "$JAR" -H "X-XSRF-TOKEN: $(xsrf)" "$SQ$1"; }
body() { printf '%s' "${1%$'\n'*}"; }
code() { printf '%s' "${1##*$'\n'}"; }

if sq_login admin "$SONAR_ADMIN_PASSWORD"; then
  echo ">> Mật khẩu admin SonarQube đã được đổi từ trước"
elif sq_login admin admin; then
  r="$(sq_post /api/users/change_password --data-urlencode "login=admin" \
        --data-urlencode "previousPassword=admin" --data-urlencode "password=${SONAR_ADMIN_PASSWORD}")"
  [[ "$(code "$r")" =~ ^20[04]$ ]] || die "Đổi mật khẩu SonarQube thất bại (HTTP $(code "$r")): $(body "$r")
   -> SONAR_ADMIN_PASSWORD cần >= 12 ký tự, có chữ hoa, chữ thường, số và ký tự đặc biệt"
  sq_login admin "$SONAR_ADMIN_PASSWORD" || die "Đã đổi mật khẩu nhưng không đăng nhập lại được"
  echo ">> Đã đổi mật khẩu admin SonarQube"
else
  die "Không đăng nhập được SonarQube bằng admin/admin lẫn SONAR_ADMIN_PASSWORD.
   -> Nếu đã đổi mật khẩu trên web, sửa SONAR_ADMIN_PASSWORD trong .env cho khớp rồi chạy lại"
fi

# Token cho Jenkins: giữ token cũ nếu còn hợp lệ, không thì sinh mới
valid="$(curl -s -H "Authorization: Bearer ${SONAR_TOKEN:-none}" "$SQ/api/authentication/validate" | jq -r .valid 2>/dev/null || true)"
if [[ -n "${SONAR_TOKEN:-}" && "$valid" == "true" ]]; then
  echo ">> SONAR_TOKEN trong .env còn hợp lệ – giữ nguyên"
else
  sq_post /api/user_tokens/revoke --data-urlencode "name=jenkins" >/dev/null || true
  r="$(sq_post /api/user_tokens/generate --data-urlencode "name=jenkins" --data-urlencode "type=GLOBAL_ANALYSIS_TOKEN")"
  TOKEN="$(body "$r" | jq -r '.token // empty' 2>/dev/null || true)"
  if [[ -z "$TOKEN" ]]; then   # bản cũ không có GLOBAL_ANALYSIS_TOKEN -> token người dùng
    r="$(sq_post /api/user_tokens/generate --data-urlencode "name=jenkins")"
    TOKEN="$(body "$r" | jq -r '.token // empty' 2>/dev/null || true)"
  fi
  [[ -n "$TOKEN" ]] || die "Không sinh được token SonarQube (HTTP $(code "$r")): $(body "$r")"
  set_env SONAR_TOKEN "$TOKEN"
  export SONAR_TOKEN="$TOKEN"
  echo ">> Đã sinh token SonarQube -> .env"
fi

# Webhook để Jenkins nhận kết quả Quality Gate (waitForQualityGate)
if sq_get /api/webhooks/list | jq -e '.webhooks[]? | select(.name=="jenkins")' >/dev/null; then
  echo ">> Webhook SonarQube -> Jenkins đã có"
else
  r="$(sq_post /api/webhooks/create --data-urlencode "name=jenkins" \
        --data-urlencode "url=http://jenkins:8080/sonarqube-webhook/")"
  [[ "$(code "$r")" == "200" ]] || die "Tạo webhook thất bại (HTTP $(code "$r")): $(body "$r")"
  echo ">> Đã tạo webhook SonarQube -> Jenkins"
fi

###############################################################################
echo "===== [3/4] Jenkins ====="
DOCKER_GID="$(docker run --rm -v /var/run/docker.sock:/var/run/docker.sock alpine:3 stat -c '%g' /var/run/docker.sock)"
set_env DOCKER_GID "$DOCKER_GID"
export DOCKER_GID
echo ">> DOCKER_GID=$DOCKER_GID"

echo ">> Build image Jenkins (lần đầu 5-10 phút)…"
docker compose build jenkins
docker compose up -d jenkins     # .env đổi (token, user) -> compose tự tạo lại container

echo -n ">> Đợi Jenkins khởi động"
http=""
for _ in $(seq 1 120); do
  http="$(curl -s -o /dev/null -w '%{http_code}' http://localhost:8080/login || true)"
  [[ "$http" == "200" ]] && break
  if [[ "$(docker inspect -f '{{.State.Status}}' nt548-cicd-jenkins-1 2>/dev/null)" == "exited" ]]; then
    echo; docker compose logs --tail 40 jenkins; die "Container Jenkins đã dừng – xem log ở trên"
  fi
  echo -n "."; sleep 5
done
echo " HTTP $http"
if [[ "$http" != "200" ]]; then
  docker compose logs --tail 40 jenkins
  die "Jenkins chưa sẵn sàng sau 10 phút – xem log ở trên"
fi

###############################################################################
echo "===== [4/4] Kiểm tra ====="
docker compose exec -T jenkins bash -c '
  docker version --format "docker {{.Server.Version}}" &&
  kubectl get nodes --no-headers &&
  trivy --version | head -1 &&
  sonar-scanner --version 2>/dev/null | grep -m1 -i "SonarScanner"' || die "Công cụ trong Jenkins chưa đủ – xem lỗi ở trên"

sleep 5
jcode="$(curl -s -o /dev/null -w '%{http_code}' -u "${JENKINS_ADMIN_USER}:${JENKINS_ADMIN_PASSWORD}" \
          "http://localhost:8080/job/${JOB}/api/json" || true)"
if [[ "$jcode" == "200" ]]; then
  echo ">> Job '$JOB' đã được JCasC tạo"
else
  echo "!! Chưa thấy job '$JOB' (HTTP $jcode). Lỗi cấu hình JCasC/Job DSL:"
  docker compose logs jenkins 2>&1 | grep -iE "casc|jobdsl|job-dsl|ConfiguratorException|SEVERE" | tail -20
fi

cat <<MSG

=============================================================
 Jenkins   : http://localhost:8080   (user: ${JENKINS_ADMIN_USER})
 SonarQube : http://localhost:9000   (user: admin)
 Ứng dụng  : http://localhost:30080  (sau khi pipeline chạy xong)
 Job       : ${JOB} -> bấm "Build Now"
=============================================================
MSG
