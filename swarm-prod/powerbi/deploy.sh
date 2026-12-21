#!/usr/bin/env bash
# Deploy da API Power BI no Docker Swarm (roda na EC2, como root, via SSM).
#
# Uso:  powerbi/deploy.sh <imagem por digest>
#   ex: powerbi/deploy.sh 665539166950.dkr.ecr.us-east-2.amazonaws.com/api-powerbi@sha256:abc...
#
# Usa /etc/prodcontrol/deploy.conf (AWS_REGION) e acrescenta, nesse mesmo arquivo:
#   POWERBI_DOMAINS="powerbi.prodcontrol.app.br"          (obrigatório, separados por vírgula)
#   POWERBI_SECRET_ID="prodcontrol/prod/powerbi"          (opcional, este é o padrão)
#   POWERBI_STACK_NAME="powerbi"                          (opcional)
# Chave pública do Cosign em /etc/prodcontrol/cosign.pub (a mesma do backend)
#
# O secret do Power BI aponta para a RÉPLICA DE LEITURA: DB_HOST/DB_PORT/DB_USER/DB_PASSWORD
# recebem os valores de REPLICA_DB_HOST/PORT/USER/PASSWORD do secret do backend.
set -euo pipefail

IMAGE_REF="${1:?informe a imagem: repo@sha256:...}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF_FILE=/etc/prodcontrol/deploy.conf
COSIGN_PUB=/etc/prodcontrol/cosign.pub
ENV_FILE="$SCRIPT_DIR/.env"

log() { echo "[$(date '+%H:%M:%S')] $*"; }
fail() { echo "ERRO: $*" >&2; exit 1; }

[ -f "$CONF_FILE" ] || fail "$CONF_FILE não encontrado"
# shellcheck disable=SC1090
source "$CONF_FILE"
: "${AWS_REGION:?}" "${POWERBI_DOMAINS:?defina POWERBI_DOMAINS em $CONF_FILE}"
SECRET_ID="${POWERBI_SECRET_ID:-prodcontrol/prod/powerbi}"
STACK_NAME="${POWERBI_STACK_NAME:-powerbi}"

[[ "$IMAGE_REF" == *@sha256:* ]] || fail "use a imagem por digest (repo@sha256:...), não por tag"
REGISTRY="${IMAGE_REF%%/*}"

docker network inspect prodcontrol_internal >/dev/null 2>&1 \
  || fail "rede prodcontrol_internal não existe: faça o deploy do stack prodcontrol antes"

log "1/6 Lendo secrets de $SECRET_ID"
SECRET_JSON="$(aws secretsmanager get-secret-value --region "$AWS_REGION" \
  --secret-id "$SECRET_ID" --query SecretString --output text)" || fail "não consegui ler o secret"

for k in DB_HOST DB_USER DB_PASSWORD; do
  jq -e --arg k "$k" '.[$k] // empty | length > 0' <<<"$SECRET_JSON" >/dev/null \
    || fail "chave $k ausente no secret"
done

umask 077
jq -r 'to_entries[] | "\(.key)=\(.value)"' <<<"$SECRET_JSON" > "$ENV_FILE.tmp"
mv "$ENV_FILE.tmp" "$ENV_FILE"
chmod 600 "$ENV_FILE"
unset SECRET_JSON

RULE=""
IFS=',' read -ra DOMAINS <<<"$POWERBI_DOMAINS"
for d in "${DOMAINS[@]}"; do
  d="$(echo "$d" | xargs)"
  [ -n "$d" ] || continue
  RULE="${RULE:+$RULE || }Host(\`$d\`)"
done
export TRAEFIK_HOST_RULE="$RULE" API_IMAGE="$IMAGE_REF"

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

log "6/6 Verificando saúde"
FIRST_DOMAIN="$(echo "${DOMAINS[0]}" | xargs)"
for _ in $(seq 1 24); do
  REPLICAS="$(docker service ls --filter "name=${STACK_NAME}_api" --format '{{.Replicas}}')"
  if [[ "$REPLICAS" =~ ^([0-9]+)/([0-9]+) ]] && [ "${BASH_REMATCH[1]}" = "${BASH_REMATCH[2]}" ] \
     && curl -fsSk --max-time 5 --resolve "$FIRST_DOMAIN:443:127.0.0.1" \
          "https://$FIRST_DOMAIN/health" >/dev/null; then
    log "api saudável ($REPLICAS) e respondendo via traefik"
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
