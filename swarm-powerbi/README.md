# API Power BI em EC2 própria (Docker Swarm + CloudFront)

A API (Python/FastAPI) roda em uma instância só dela. Nada aqui toca na EC2 de produção.

```
Power BI -> CloudFront -> EC2 (traefik -> api) -> réplica de leitura do Postgres
```

| Arquivo | Para quê |
| --- | --- |
| `docker-stack.yml` | Stack `powerbi`: traefik (HTTPS da origem) e api |
| `deploy.sh` | Lê o secret, verifica a assinatura, faz o `docker stack deploy` e testa API + banco |
| `bootstrap/` | Preparo da EC2 (Ubuntu 24.04 arm64) e permissões da instância |
| `iam/` | Roles do GitHub Actions (OIDC) |
| `cloudfront/distribution.json` | Modelo da distribuição |

O deploy é automático: merge no `main` do `api-power-bi` dispara o workflow
`Deploy API Power BI (Swarm)`, que gera a imagem, assina e atualiza a instância com a tag
`Name=prodcontrol-powerbi-swarm`.

> **Rede:** o Swarm é iniciado com `--default-addr-pool 10.200.0.0/16`. Com o pool padrão, a rede
> interna fica em `10.0.1.0/24`, igual à subnet da réplica, e o contêiner não alcança o banco.

## Preparação única

Comandos para o **AWS CloudShell** em `us-east-2`, na mesma sessão. Antes, faça o merge desta pasta
no `main`: a instância clona este repositório.

```bash
export AWS_REGION=us-east-2 AWS_PAGER=""
git clone https://github.com/Team-ProdControl/prodsistem-setups.git && cd prodsistem-setups/swarm-powerbi
```

### 1. Token da Cloudflare

No painel da Cloudflare: **My Profile → API Tokens → Create Token**, restrito à zona
`prodcontrol.app.br`, com **duas** permissões: **Zone → Zone → Read** e **Zone → DNS → Edit** (o modelo
"Edit zone DNS" traz só a segunda). O traefik usa esse token para emitir o certificado da origem.

### 2. Secret

Acrescenta duas chaves ao secret que já existe, sem exibir valores. O segredo `ORIGIN_VERIFY` é
enviado pelo CloudFront; a API recusa quem não o traz.

```bash
read -rsp "Token da Cloudflare: " CF_TOKEN; echo
ORIGIN_VERIFY=$(openssl rand -hex 24)
aws secretsmanager get-secret-value --secret-id prodcontrol/prod/powerbi --query SecretString --output text \
  | jq --arg t "$CF_TOKEN" --arg o "$ORIGIN_VERIFY" '. + {CF_DNS_API_TOKEN:$t, ORIGIN_VERIFY:$o}' > /tmp/s.json
jq keys /tmp/s.json      # DB_ADMIN DB_HOST DB_PASSWORD DB_PORT DB_SSLMODE DB_USER + as duas novas
aws secretsmanager put-secret-value --secret-id prodcontrol/prod/powerbi --secret-string file:///tmp/s.json >/dev/null
rm /tmp/s.json; unset CF_TOKEN
```

### 3. Permissões

```bash
aws iam create-role --role-name prodcontrol-powerbi-ec2-role \
  --assume-role-policy-document file://bootstrap/trust-policy.json >/dev/null
aws iam attach-role-policy --role-name prodcontrol-powerbi-ec2-role \
  --policy-arn arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore
aws iam put-role-policy --role-name prodcontrol-powerbi-ec2-role \
  --policy-name prodcontrol-powerbi-runtime --policy-document file://bootstrap/iam-policy.json
aws iam create-instance-profile --instance-profile-name prodcontrol-powerbi-ec2-profile >/dev/null
aws iam add-role-to-instance-profile --instance-profile-name prodcontrol-powerbi-ec2-profile \
  --role-name prodcontrol-powerbi-ec2-role

# O GitHub Actions passa a mandar comandos só para a instância nova
aws iam put-role-policy --role-name gha-api-power-bi-swarm-deploy \
  --policy-name gha-api-power-bi-swarm-deploy --policy-document file://iam/policy-deploy.json
```

### 4. Rede

Usa a VPC e a subnet pública da instância de produção (só leitura sobre ela).

```bash
read -r VPC_ID SUBNET_ID <<<"$(aws ec2 describe-instances \
  --filters Name=tag:Name,Values=prodcontrol-prod-swarm Name=instance-state-name,Values=running \
  --query 'Reservations[0].Instances[0].[VpcId,SubnetId]' --output text)"
PL_ID=$(aws ec2 describe-managed-prefix-lists \
  --filters Name=prefix-list-name,Values=com.amazonaws.global.cloudfront.origin-facing \
  --query 'PrefixLists[0].PrefixListId' --output text)
echo "$VPC_ID $SUBNET_ID $PL_ID"     # os três precisam aparecer

SG_ID=$(aws ec2 create-security-group --group-name prodcontrol-powerbi-swarm \
  --description "API Power BI - HTTPS so do CloudFront" --vpc-id "$VPC_ID" --query GroupId --output text)
# A lista do CloudFront ocupa 55 das 60 regras: não acrescente outras a este grupo
aws ec2 authorize-security-group-ingress --group-id "$SG_ID" \
  --ip-permissions "IpProtocol=tcp,FromPort=443,ToPort=443,PrefixListIds=[{PrefixListId=$PL_ID}]" >/dev/null

# Libera a réplica para esta instância
read -rp "Identificador da réplica no RDS: " REPLICA_ID
DB_SG=$(aws rds describe-db-instances --db-instance-identifier "$REPLICA_ID" \
  --query 'DBInstances[0].VpcSecurityGroups[0].VpcSecurityGroupId' --output text)
aws ec2 authorize-security-group-ingress --group-id "$DB_SG" --protocol tcp --port 5432 \
  --source-group "$SG_ID" >/dev/null
```

> Se o grupo da réplica for gerenciado pelo Terraform, inclua a regra lá também.

### 5. EC2 e IP

`t4g.small` (2 vCPU, 2 GB). `CpuCredits=standard` evita cobrança extra por pico de CPU.

```bash
AMI_ID=$(aws ssm get-parameter \
  --name /aws/service/canonical/ubuntu/server/24.04/stable/current/arm64/hvm/ebs-gp3/ami-id \
  --query Parameter.Value --output text)
INSTANCE_ID=$(aws ec2 run-instances --image-id "$AMI_ID" --instance-type t4g.small \
  --subnet-id "$SUBNET_ID" --security-group-ids "$SG_ID" --associate-public-ip-address \
  --iam-instance-profile Name=prodcontrol-powerbi-ec2-profile \
  --credit-specification CpuCredits=standard \
  --metadata-options HttpTokens=required,HttpEndpoint=enabled,HttpPutResponseHopLimit=1 \
  --block-device-mappings 'DeviceName=/dev/sda1,Ebs={VolumeSize=12,VolumeType=gp3,Encrypted=true}' \
  --user-data file://bootstrap/user-data.sh \
  --tag-specifications \
    'ResourceType=instance,Tags=[{Key=Name,Value=prodcontrol-powerbi-swarm},{Key=Project,Value=prodcontrol}]' \
    'ResourceType=volume,Tags=[{Key=Name,Value=prodcontrol-powerbi-swarm-root},{Key=Project,Value=prodcontrol}]' \
  --query 'Instances[0].InstanceId' --output text)
EIP_ALLOC=$(aws ec2 allocate-address --domain vpc \
  --tag-specifications 'ResourceType=elastic-ip,Tags=[{Key=Name,Value=prodcontrol-powerbi-swarm}]' \
  --query AllocationId --output text)
aws ec2 wait instance-running --instance-ids "$INSTANCE_ID"
aws ec2 associate-address --instance-id "$INSTANCE_ID" --allocation-id "$EIP_ALLOC" >/dev/null
aws ec2 describe-addresses --allocation-ids "$EIP_ALLOC" --query 'Addresses[0].PublicIp' --output text
```

Na **Cloudflare**, crie o registro **A** `origem-powerbi` → esse IP, como **Somente DNS** (nuvem cinza).

Acompanhe pelo Session Manager: `sudo tail -f /var/log/powerbi-bootstrap.log` até "Bootstrap concluído".

### 6. Primeiro deploy

Faça o merge do PR do `api-power-bi` (ou **Actions → Deploy API Power BI (Swarm) → Run workflow**).
Depois confira, na instância, se o certificado saiu (não pode haver erro de `acme`):

```bash
sudo docker service logs --since 15m powerbi_traefik 2>&1 | grep -iE 'acme|error'
echo | openssl s_client -connect 127.0.0.1:443 -servername origem-powerbi.prodcontrol.app.br 2>/dev/null \
  | openssl x509 -noout -issuer -enddate      # emissor: Let's Encrypt
```

### 7. Certificado do CloudFront

Precisa ficar em `us-east-1`.

```bash
CERT_ARN=$(aws acm request-certificate --region us-east-1 --domain-name powerbi.prodcontrol.app.br \
  --validation-method DNS --query CertificateArn --output text); sleep 10
aws acm describe-certificate --region us-east-1 --certificate-arn "$CERT_ARN" \
  --query 'Certificate.DomainValidationOptions[0].ResourceRecord' --output table
```

Crie na Cloudflare o **CNAME** mostrado, como **Somente DNS**, e espere:

```bash
aws acm wait certificate-validated --region us-east-1 --certificate-arn "$CERT_ARN" && echo validado
```

### 8. CloudFront

Cobrança por consumo (1 TB/mês grátis). **Não** mude para o plano fixo gratuito, que tem 100 GB.
Cache desligado: os dados são de cada empresa.

```bash
ORIGIN_VERIFY=$(aws secretsmanager get-secret-value --secret-id prodcontrol/prod/powerbi \
  --query SecretString --output text | jq -r .ORIGIN_VERIFY)
jq --arg r "powerbi-$(date +%s)" --arg c "$CERT_ARN" --arg o "$ORIGIN_VERIFY" \
  '.CallerReference=$r | .ViewerCertificate.ACMCertificateArn=$c
   | .Origins.Items[0].CustomHeaders.Items[0].HeaderValue=$o' cloudfront/distribution.json > /tmp/dist.json
aws cloudfront create-distribution --distribution-config file:///tmp/dist.json \
  --query 'Distribution.[Id,DomainName]' --output text
rm /tmp/dist.json; unset ORIGIN_VERIFY
```

Quando a distribuição estiver **Enabled/Deployed**, troque na Cloudflare o registro `powerbi` por um
**CNAME** para o domínio `xxxx.cloudfront.net`, como **Somente DNS**. Com a nuvem laranja, o tráfego
passaria pelas duas CDNs sem ganho.

### 9. Teste

```bash
curl -s https://powerbi.prodcontrol.app.br/health                      # {"status":"ok"}
read -rsp "API key: " K; echo
curl -s -H "X-API-Key: $K" https://powerbi.prodcontrol.app.br/me       # empresa certa
curl -s -o /dev/null -D - -H "X-API-Key: $K" -H "Accept-Encoding: gzip" \
  "https://powerbi.prodcontrol.app.br/assets?limit=500" | grep -iE 'HTTP/|content-encoding|x-cache'
```

Esperado: `content-encoding: gzip` e `x-cache: Miss from cloudfront`.

### 10. Tirar a API antiga do Swarm de produção

Só depois do teste. Na instância `prodcontrol-prod-swarm`: `sudo docker stack rm powerbi`.
Remove apenas o stack `powerbi`; o `prodcontrol` não é afetado.

## Usuário do banco

Recomendado: um usuário só de leitura, exclusivo da API, criado no banco principal (replica sozinho).

```sql
CREATE ROLE powerbi_ro LOGIN PASSWORD '...';
ALTER ROLE powerbi_ro SET default_transaction_read_only = on;
GRANT pg_read_all_data TO powerbi_ro;   -- PostgreSQL 14 ou mais novo
```

Depois, troque `DB_USER` e `DB_PASSWORD` no secret e rode o workflow.

## Voltar atrás

- Versão anterior da API: `sudo docker service rollback powerbi_api`.
