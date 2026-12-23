#!/usr/bin/env bash
# Deploy da API Power BI na EC2 própria, com Docker Swarm (roda como root, via SSM).
#
# Uso:  swarm-powerbi/deploy.sh <imagem por digest>
#   ex: deploy.sh 665539166950.dkr.ecr.us-east-2.amazonaws.com/api-powerbi@sha256:abc...
#
# Configuração em /etc/powerbi/deploy.conf (criado pelo user-data):
#   AWS_REGION, SECRET_ID, ORIGIN_DOMAIN, ACME_EMAIL, STACK_NAME (opcional)
# Chave pública do Cosign em /etc/powerbi/cosign.pub (a mesma do backend)
#
# Chaves do secret: DB_* (réplica de leitura), CF_DNS_API_TOKEN e ORIGIN_VERIFY.
set -euo pipefail

IMAGE_REF="${1:?informe a imagem: repo@sha256:...}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF_FILE=/etc/powerbi/deploy.conf
COSIGN_PUB=/etc/powerbi/cosign.pub
ENV_FILE="$SCRIPT_DIR/.env"

log() { echo "[$(date '+%H:%M:%S')] $*"; }
fail() { echo "ERRO: $*" >&2; exit 1; }

[ -f "$CONF_FILE" ] || fail "$CONF_FILE não encontrado"
# shellcheck disable=SC1090
source "$CONF_FILE"
: "${AWS_REGION:?}" "${SECRET_ID:?}" "${ORIGIN_DOMAIN:?}" "${ACME_EMAIL:?}"
STACK_NAME="${STACK_NAME:-powerbi}"

[[ "$IMAGE_REF" == *@sha256:* ]] || fail "use a imagem por digest (repo@sha256:...), não por tag"
REGISTRY="${IMAGE_REF%%/*}"

log "1/6 Lendo secrets de $SECRET_ID"
SECRET_JSON="$(aws secretsmanager get-secret-value --region "$AWS_REGION" \
  --secret-id "$SECRET_ID" --query SecretString --output text)" || fail "não consegui ler o secret"

for k in DB_HOST DB_USER DB_PASSWORD CF_DNS_API_TOKEN ORIGIN_VERIFY; do
  jq -e --arg k "$k" '.[$k] // empty | length > 0' <<<"$SECRET_JSON" >/dev/null \
    || fail "chave $k ausente no secret"
done

# O contêiner da API só recebe o que usa; os segredos do traefik ficam fora
umask 077
jq -r 'del(.CF_DNS_API_TOKEN, .ORIGIN_VERIFY) | to_entries[] | "\(.key)=\(.value)"' <<<"$SECRET_JSON" > "$ENV_FILE.tmp"
mv "$ENV_FILE.tmp" "$ENV_FILE"
chmod 600 "$ENV_FILE"
CF_DNS_API_TOKEN="$(jq -r .CF_DNS_API_TOKEN <<<"$SECRET_JSON")"
ORIGIN_VERIFY="$(jq -r .ORIGIN_VERIFY <<<"$SECRET_JSON")"
unset SECRET_JSON
[[ "$ORIGIN_VERIFY" =~ ^[A-Za-z0-9]{32,}$ ]] || fail "ORIGIN_VERIFY: use 32 ou mais letras e números"
export CF_DNS_API_TOKEN ORIGIN_VERIFY ORIGIN_DOMAIN ACME_EMAIL API_IMAGE="$IMAGE_REF"

log "2/6 Login no ECR ($REGISTRY)"
aws ecr get-login-password --region "$AWS_REGION" | docker login --username AWS --password-stdin "$REGISTRY" >/dev/null

log "3/6 Verificando assinatura Cosign"
if [ -s "$COSIGN_PUB" ]; then
  cosign verify --key "$COSIGN_PUB" "$IMAGE_REF" >/dev/null || fail "assinatura inválida para $IMAGE_REF"
  log "assinatura OK"
else
  fail "$COSIGN_PUB ausente: deploy bloqueado sem verificação de assinatura"
fi

log "4/6 Baixando imagem"
docker pull -q "$IMAGE_REF" >/dev/null

log "5/6 docker stack deploy ($STACK_NAME)"
cd "$SCRIPT_DIR"
docker stack deploy --with-registry-auth --prune --detach=false \
  -c docker-stack.yml "$STACK_NAME"

log "6/6 Verificando saúde (API e réplica do banco)"
for _ in $(seq 1 24); do
  REPLICAS="$(docker service ls --filter "name=${STACK_NAME}_api" --format '{{.Replicas}}')"
  # /ready consulta o banco: pega erro de rede ou de senha que o /health não vê.
  # O header vai por stdin para o segredo não aparecer na lista de processos.
  if [[ "$REPLICAS" =~ ^([0-9]+)/([0-9]+) ]] && [ "${BASH_REMATCH[1]}" = "${BASH_REMATCH[2]}" ] \
     && curl -fsSk --max-time 25 --resolve "$ORIGIN_DOMAIN:443:127.0.0.1" -H @- \
          "https://$ORIGIN_DOMAIN/ready" <<<"X-Origin-Verify: $ORIGIN_VERIFY" >/dev/null; then
    log "api saudável ($REPLICAS), respondendo via traefik e lendo a réplica"
    docker image prune -af --filter "until=168h" >/dev/null || true
    log "Deploy concluído: $IMAGE_REF"
    exit 0
  fi
  sleep 10
done

echo "Deploy não ficou saudável em 4 min. Estado atual:" >&2
docker service ps --no-trunc "${STACK_NAME}_api" | head -20 >&2 || true
log "Executando rollback do serviço api"
docker service rollback "${STACK_NAME}_api" || true
exit 1
