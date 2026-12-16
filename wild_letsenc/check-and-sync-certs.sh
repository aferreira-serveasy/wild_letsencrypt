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
