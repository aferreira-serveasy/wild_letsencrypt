# wild_letsencrypt
Como utilizar o wildcard do lets encrypt para ambiente Froxlor

# Automação de Certificados SSL Wildcard com Certbot, Cloudflare e Froxlor

Este guia descreve o procedimento completo para automatizar a emissão, renovação e sincronização de certificados SSL *wildcard* (incluindo o domínio raiz/apex) através do **Certbot** (`dns-cloudflare`), **API da Cloudflare** e **Froxlor CLI**.

---

## Arquitetura da Solução

1. **Validação DNS-01 Automática:** O Certbot utiliza o *plugin* `certbot-dns-cloudflare` e um *API Token* da Cloudflare para criar e remover automaticamente os registos `TXT` em `_acme-challenge.<dominio>`.
2. **Gestão Centralizada por JSON:** Um ficheiro `ssl-domains.json` define os domínios a monitorizar, o utilizador da API do Froxlor e o limite de idade (ex.: 60 dias) para renovação.
3. **Integração com Froxlor CLI:** Quando um certificado não existe ou ultrapassa o limite de dias definido, o *script* renova-o, converte as quebras de linha dos ficheiros PEM para `\r\n` (exigido pelo payload JSON da API do Froxlor), atualiza/adiciona o certificado via `Certificates.update` / `Certificates.add` e força a regeneração das configurações (`froxlor:cron --run-task=1`).
4. **Monitorização Horária:** Uma tarefa `cron` executa o *script* de hora em hora.

---

## 1. Instalação do Certbot e do Plugin Cloudflare

Em sistemas Debian/Ubuntu, atualize os repositórios e instale o Certbot juntamente com o *plugin* DNS da Cloudflare:

```bash
apt update
apt install -y certbot python3-certbot-dns-cloudflare jq
```

### Verificação
Confirme que o *plugin* `dns-cloudflare` é reconhecido pelo Certbot:

```bash
certbot plugins
```
> **Resultado esperado:** Deve aparecer o autenticador `dns-cloudflare` na lista.

---

## 2. Criação do API Token na Cloudflare

Para permitir que o Certbot gere registos `TXT` sem expor a *Global API Key*:

1. Aceda ao painel da **Cloudflare** -> **My Profile** -> **API Tokens** -> **Create Token**.
2. Escolha **Create Custom Token** e configure:
   - **Permissions:** `Zone` -> `DNS` -> `Edit` *(atenção: não selecionar "Account DNS Settings")*.
   - **Zone Resources:** `Include` -> `Specific zone` -> selecione o seu domínio (ex.: `seudominio.com`).
   - **Client IP Address Filtering:**
     - Em **servidores de produção com IP estático**, pode restringir aos endereços IPv4 e IPv6 fixos do servidor.
     - Em **ambientes atrás de NAT / IP dinâmico**, deixe desativado para evitar falhas de autenticação (`erro 9109`).
3. Gere o *token* e copie-o.

---

## 3. Estrutura de Diretórios e Credenciais

Crie uma pasta dedicada (por exemplo, `/home/seu_user/wild_letsenc/`) e guarde o *token* num ficheiro protegido:

```bash
mkdir -p /home/seu_user/wild_letsenc
cat << 'EOF' > /home/seu_user/wild_letsenc/cloudflare.ini
dns_cloudflare_api_token = SEU_API_TOKEN_DA_CLOUDFLARE
EOF
chmod 600 /home/seu_user/wild_letsenc/cloudflare.ini
```

### Verificação
```bash
ls -la /home/seu_user/wild_letsenc/cloudflare.ini
```
> **Resultado esperado:** Permissões `-rw-------` (`600`) pertencentes ao `root`.

---

## 4. Ficheiro de Configuração JSON (`ssl-domains.json`)

Crie o ficheiro `/home/seu_user/wild_letsenc/ssl-domains.json` com os parâmetros do Froxlor e a lista de domínios:

```bash
cat << 'EOF' > /home/seu_user/wild_letsenc/ssl-domains.json
{
  "froxlor_cli": "/var/www/html/froxlor/bin/froxlor-cli",
  "api_user": "seu_user",
  "renew_after_days": 60,
  "cloudflare_credentials": "/home/seu_user/wild_letsenc/cloudflare.ini",
  "domains": [
    {
      "domain": "seudominio.com",
      "include_apex": true,
      "dns_provider": "cloudflare"
    }
  ]
}
EOF
```

### Parâmetros
- `froxlor_cli`: Caminho absoluto para o executável CLI do Froxlor.
- `api_user`: Utilizador da API do Froxlor com permissões no módulo `Certificates`.
- `renew_after_days`: Idade máxima do certificado (em dias) antes de disparar a renovação.
- `include_apex`: Se `true`, emite o certificado para `*.dominio.com` e `dominio.com`.

### Verificação
Valide a sintaxe do JSON:
```bash
python3 -m json.tool /home/seu_user/wild_letsenc/ssl-domains.json
```

---

## 5. Script de Verificação, Renovação e Sincronização (`check-and-sync-certs.sh`)

Crie o *script* `/home/seu_user/wild_letsenc/check-and-sync-certs.sh`:

```bash
cat << 'EOF' > /home/seu_user/wild_letsenc/check-and-sync-certs.sh
#!/usr/bin/env bash
set -euo pipefail

CONFIG_FILE="/home/seu_user/wild_letsenc/ssl-domains.json"
FROXLOR_SSL_DIR="/etc/ssl/froxlor-custom"
LE_LIVE_BASE="/etc/letsencrypt/live"
LOG_FILE="/home/seu_user/wild_letsenc/ssl-sync.log"

log() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "$LOG_FILE"
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || { log "ERRO: comando '$1' não encontrado."; exit 1; }
}

require_cmd python3
require_cmd openssl
require_cmd certbot
require_cmd flock
require_cmd php

to_crlf_json_str() {
  python3 -c '
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as f:
    data = f.read().replace("\r\n", "\n").replace("\n", "\r\n")
print(json.dumps(data))
' "$1"
}

renew_cert_cloudflare() {
  local domain="$1"
  local include_apex="$2"
  local cf_ini="$3"

  local -a domains_args
  domains_args=(-d "*.${domain}")
  if [[ "$include_apex" == "true" ]]; then
    domains_args+=(-d "${domain}")
  fi

  log "A renovar/emitir certificado via Cloudflare DNS-01 para ${domain}..."
  certbot certonly \
    --non-interactive \
    --agree-tos \
    --dns-cloudflare \
    --dns-cloudflare-credentials "$cf_ini" \
    --dns-cloudflare-propagation-seconds 20 \
    "${domains_args[@]}"
}

sync_froxlor_cert() {
  local cli="$1"
  local api_user="$2"
  local domain="$3"

  local cert_path="${LE_LIVE_BASE}/${domain}/cert.pem"
  local key_path="${LE_LIVE_BASE}/${domain}/privkey.pem"
  local chain_path="${LE_LIVE_BASE}/${domain}/chain.pem"

  for f in "$cert_path" "$key_path" "$chain_path"; do
    [[ -f "$f" ]] || { log "ERRO: ficheiro em falta: $f"; return 1; }
  done

  local cert_json key_json chain_json payload
  cert_json=$(to_crlf_json_str "$cert_path")
  key_json=$(to_crlf_json_str "$key_path")
  chain_json=$(to_crlf_json_str "$chain_path")

  payload="{\"domainname\":\"${domain}\",\"ssl_cert_file\":${cert_json},\"ssl_key_file\":${key_json},\"ssl_cert_chainfile\":${chain_json}}"

  if "$cli" froxlor:api-call "$api_user" Certificates.get "{\"domainname\":\"${domain}\"}" >/dev/null 2>&1; then
    log "A atualizar certificado existente no Froxlor para ${domain}..."
    "$cli" froxlor:api-call "$api_user" Certificates.update "$payload" >/dev/null
  else
    log "A adicionar certificado no Froxlor para ${domain}..."
    "$cli" froxlor:api-call "$api_user" Certificates.add "$payload" >/dev/null
  fi

  log "Certificado sincronizado no Froxlor para ${domain}."
  log "A forçar regeneração de configurações no Froxlor..."
  flock -w 120 /tmp/froxlor-cron-task1.lock \
    php "$cli" froxlor:cron --run-task=1 --no-interaction >/dev/null
  log "Configurações do Froxlor regeneradas para ${domain}."
}

FROXLOR_CLI=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["froxlor_cli"])' "$CONFIG_FILE")
API_USER=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["api_user"])' "$CONFIG_FILE")
RENEW_DAYS=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("renew_after_days", 60))' "$CONFIG_FILE")
CF_INI=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("cloudflare_credentials", "/home/seu_user/wild_letsenc/cloudflare.ini"))' "$CONFIG_FILE")
NOW_EPOCH=$(date -u +%s)
THRESHOLD_SECONDS=$((RENEW_DAYS * 86400))

while IFS=$'\t' read -r domain include_apex dns_provider; do
  crt_file="${FROXLOR_SSL_DIR}/${domain}.crt"

  if [[ ! -f "$crt_file" ]]; then
    log "AVISO: ${crt_file} não existe para ${domain}. A emitir via ${dns_provider}..."
    renew_cert_cloudflare "$domain" "$include_apex" "$CF_INI"
    sync_froxlor_cert "$FROXLOR_CLI" "$API_USER" "$domain"
    continue
  fi

  not_before_str=$(openssl x509 -in "$crt_file" -noout -startdate | sed 's/^notBefore=//')
  not_before_epoch=$(date -u -d "$not_before_str" +%s)
  age_days=$(( (NOW_EPOCH - not_before_epoch) / 86400 ))

  if (( (NOW_EPOCH - not_before_epoch) > THRESHOLD_SECONDS )); then
    log "RENOVAR: ${domain} tem ${age_days} dias (limite: ${RENEW_DAYS} dias)."
    renew_cert_cloudflare "$domain" "$include_apex" "$CF_INI"
    sync_froxlor_cert "$FROXLOR_CLI" "$API_USER" "$domain"
  else
    log "OK: ${domain} emitido há ${age_days} dias (limite: ${RENEW_DAYS} dias)."
  fi
done < <(python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
for item in d.get("domains", []):
    dom = item["domain"]
    apex = str(item.get("include_apex", False)).lower()
    prov = item.get("dns_provider", "cloudflare")
    print(f"{dom}\t{apex}\t{prov}")
' "$CONFIG_FILE")
EOF
```

Atribua permissão de execução e valide a sintaxe do *script*:

```bash
chmod +x /home/seu_user/wild_letsenc/check-and-sync-certs.sh
bash -n /home/seu_user/wild_letsenc/check-and-sync-certs.sh
```

---

## 6. Configuração do Froxlor para Wildcard e SSL

Para que o Froxlor aceite e aplique corretamente o certificado *wildcard* e os subdomínios associados sem conflitos com a gestão interna de certificados do painel, o domínio deve ser configurado com os seguintes parâmetros:

1. **Selecionar `Wildcard` em `ServerAlias value for the domain`:** Garante que o *virtual host* fica preparado para responder ao *wildcard* (`*.dominio`).
2. **Ativar `Enable usage of SSL`:** Habilita a secção HTTPS e a utilização de certificados SSL/TLS no domínio.
3. **Selecionar `SSL IP address(es)`:** Define o(s) endereço(s) IP SSL onde o *virtual host* seguro será escutado.
4. **Manter `Use Let's Encrypt` desativado:** Evita que o Froxlor tente gerir ou sobrescrever o certificado por conta própria, deixando a emissão/renovação via Cloudflare DNS-01 e a sincronização (`Certificates.add` / `Certificates.update` + `froxlor:cron --run-task=1`) totalmente a cargo do *script*.

### Verificação no Froxlor

* Confirme no painel do Froxlor que o domínio tem **SSL ativo**, o **IP SSL** selecionado, o **ServerAlias** definido como **Wildcard** e a opção **Use Let's Encrypt** **desmarcada/desativada**.
* Após correr o *script* e o `froxlor:cron --run-task=1`, confirme que o ficheiro `/etc/ssl/froxlor-custom/<dominio>.crt` foi gerado/atualizado e que `apachectl configtest` devolve `Syntax OK`.

---

## 7. Testes e Validação

### 7.1 Teste de Simulação (`--dry-run`)
Antes de emitir certificados reais, valide a autenticação da Cloudflare e a criação/remoção do registo `_acme-challenge`:

```bash
certbot certonly \
  --dry-run \
  --non-interactive \
  --agree-tos \
  --dns-cloudflare \
  --dns-cloudflare-credentials /home/seu_user/wild_letsenc/cloudflare.ini \
  --dns-cloudflare-propagation-seconds 20 \
  -d "*.seudominio.com" \
  -d "seudominio.com"
```
> **Resultado esperado:** `The dry run was successful.`

### 7.2 Execução Manual do Script
Corra o *script* diretamente para emitir/verificar o certificado e sincronizar com o Froxlor:

```bash
/home/seu_user/wild_letsenc/check-and-sync-certs.sh
cat /home/seu_user/wild_letsenc/ssl-sync.log
```

### 7.3 Verificar o Certificado Gerado pelo Froxlor e o Apache
```bash
openssl x509 -in /etc/ssl/froxlor-custom/seudominio.com.crt -noout -dates -subject
apachectl configtest
```

---

## 8. Agendamento no `cron`

Configure o `crontab` do utilizador `root` para correr o *script* de hora em hora (por exemplo, ao minuto `15`):

```bash
crontab -e
```

Adicione a linha:

```cron
15 * * * * /home/seu_user/wild_letsenc/check-and-sync-certs.sh >/dev/null 2>&1
```

### Verificação Final
Confirme que o agendamento ficou ativo:
```bash
crontab -l
```

---

## Notas de Manutenção

- **Limpeza de registos antigos:** Se anteriormente utilizou validação `--manual`, pode apagar qualquer registo residual `TXT` em `_acme-challenge.<dominio>` na Cloudflare; o *plugin* automático cria e remove os registos dinamicamente.
- **Adicionar novos domínios:** Basta adicionar um novo objeto ao *array* `"domains"` em `/home/seu_user/wild_letsenc/ssl-domains.json` (garantindo que o *API Token* da Cloudflare tem acesso à respetiva zona DNS).
- **Rate Limits da Let's Encrypt:** Evite apagar e reemitir o mesmo certificado repetidamente num curto período, pois a Let's Encrypt impõe um limite de 5 certificados duplicados por semana.