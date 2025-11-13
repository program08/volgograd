#!/bin/bash
set -euo pipefail

# ========= Настройки по умолчанию =========
INSTALL_DIR="/opt/remnashop"
NGINX_DIR="$INSTALL_DIR/nginx"
SCRIPTS_DIR="$INSTALL_DIR/scripts"
BOT_COMPOSE_URL="https://raw.githubusercontent.com/snoups/remnashop/refs/heads/main/docker-compose.prod.external.yml"
ENV_URL="https://raw.githubusercontent.com/snoups/remnashop/refs/heads/main/.env.example"
NETWORK_NAME="remnawave-network"
GEN_SCRIPT="$SCRIPTS_DIR/generate_letsencrypt_http.sh"
USE_STAGING_CA="false"
FORCE_RENEWAL="false"

# ========= Цвета и логгирование =========
COLOR_RESET="\033[0m"
COLOR_GREEN="\033[1;32m"
COLOR_YELLOW="\033[1;33m"
COLOR_RED="\033[1;31m"

info() { echo -e "${COLOR_GREEN}[*]${COLOR_RESET} $*"; }
warn() { echo -e "${COLOR_YELLOW}[!]${COLOR_RESET} $*"; }
err()  { echo -e "${COLOR_RED}[x]${COLOR_RESET} $*";  }
ask()  { read -rp "$(echo -e "${COLOR_GREEN}[?]${COLOR_RESET} $*")" __ans || true; echo "${__ans:-}"; }

require_root() {
  if [[ $EUID -ne 0 ]]; then
    err "Запустите скрипт с правами root"
    exit 1
  fi
}

pause() { read -rp "Нажмите Enter для продолжения..." || true; }

# ========= Глобальные переменные =========
BOT_DOMAIN=""
PANEL_DOMAIN=""
EMAIL_FOR_CERT=""

BOT_TOKEN=""
BOT_DEV_ID=""
SUPPORT_USERNAME=""
BOT_MINI_APP_URL=""

REMNAWAVE_HOST=""
REMNAWAVE_TOKEN=""
REMNAWAVE_WEBHOOK_SECRET=""
REMNAWAVE_COOKIE=""
REMNAWAVE_CADDY_TOKEN=""

# ========= Вспомогательные =========
ensure_dirs() {
  mkdir -p "$INSTALL_DIR" "$NGINX_DIR" "$SCRIPTS_DIR"
}

wait_for_apt() {
  info "Проверяю готовность apt/dpkg"
  systemctl stop unattended-upgrades apt-daily.service apt-daily-upgrade.service >/dev/null 2>&1 || true
  local locks=(/var/lib/dpkg/lock-frontend /var/lib/apt/lists/lock)
  local waited=0
  while fuser "${locks[@]}" >/dev/null 2>&1; do
    if (( waited == 0 )); then
      warn "Apt занят другим процессом. Ожидаю освобождения..."
    fi
    sleep 5
    waited=$((waited + 5))
    if (( waited % 30 == 0 )); then
      warn "Apt все еще занят (ожидание ${waited}с). Если это затянулось, проверьте процессы unattended-upgrades."
    fi
  done
  rm -f "${locks[@]}"
}

write_generate_script() {
  info "Обновляю скрипт генерации сертификатов ($GEN_SCRIPT)"
  mkdir -p "$SCRIPTS_DIR"
  cat > "$GEN_SCRIPT" <<'GENERATE'
#!/bin/bash

set -euo pipefail

COLOR_RESET="\033[0m"
COLOR_GREEN="\033[1;32m"
COLOR_YELLOW="\033[1;33m"
COLOR_RED="\033[1;31m"
COLOR_GRAY="\033[0;37m"

print_info() {
    echo -e "${COLOR_GREEN}[*]${COLOR_RESET} $*"
}

print_warn() {
    echo -e "${COLOR_YELLOW}[!]${COLOR_RESET} $*"
}

print_error() {
    echo -e "${COLOR_RED}[x]${COLOR_RESET} $*"
}

ask_confirm() {
    local prompt="$1"
    local default="${2:-y}"
    local answer

    if [[ "$default" == "y" ]]; then
        read -rp "$(echo -e "${COLOR_GREEN}[?]${COLOR_RESET} ${prompt} [Y/n]: ")" answer || return 1
        answer=${answer:-y}
    else
        read -rp "$(echo -e "${COLOR_GREEN}[?]${COLOR_RESET} ${prompt} [y/N]: ")" answer || return 1
        answer=${answer:-n}
    fi

    [[ "${answer,,}" == "y" || "${answer,,}" == "yes" ]]
}

die() {
    print_error "$*"
    exit 1
}

check_root() {
    if [[ $EUID -ne 0 ]]; then
        die "Скрипт необходимо запускать с правами root."
    fi
}

check_os() {
    if ! grep -qE "bullseye|bookworm|trixie|jammy|noble" /etc/os-release; then
        die "Поддерживаются только Debian 11/12/13 и Ubuntu 22.04/24.04."
    fi
}

wait_for_apt() {
    systemctl stop unattended-upgrades apt-daily.service apt-daily-upgrade.service >/dev/null 2>&1 || true
    local locks=(/var/lib/dpkg/lock-frontend /var/lib/apt/lists/lock)
    while fuser "${locks[@]}" >/dev/null 2>&1; do
        print_warn "Apt занят другим процессом. Ожидаю освобождения..."
        sleep 5
    done
    rm -f "${locks[@]}"
}

ensure_dependencies() {
    local packages=(certbot curl dnsutils python3)
    local missing=()

    for pkg in "${packages[@]}"; do
        if ! dpkg -s "$pkg" >/dev/null 2>&1; then
            missing+=("$pkg")
        fi
    done

    if [[ ${#missing[@]} -gt 0 ]]; then
        wait_for_apt
        print_info "Устанавливаю необходимые пакеты: ${missing[*]}"
        apt-get update -y >/dev/null
        apt-get install -y "${missing[@]}" >/dev/null
    fi
}

get_public_ipv4() {
    curl -s --fail --max-time 10 https://ifconfig.me || \
    curl -s --fail --max-time 10 https://api.ipify.org || \
    curl -s --fail --max-time 10 https://ipinfo.io/ip || \
    echo ""
}

cidr_contains_ip() {
    python3 - "$@" <<'PYCODE'
import ipaddress
import sys

ip = sys.argv[1]
cidr = sys.argv[2]

try:
    network = ipaddress.ip_network(cidr.strip(), strict=False)
    address = ipaddress.ip_address(ip.strip())
    if address in network:
        sys.exit(0)
except ValueError:
    pass

sys.exit(1)
PYCODE
}

verify_domain() {
    local domain="$1"
    local force_skip="$2"
    local allow_cf_proxy="${3:-false}"

    if [[ "$force_skip" == "true" ]]; then
        return 0
    fi

    local domain_ip
    domain_ip=$(dig +short A "$domain" | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -n 1 || true)

    if [[ -z "$domain_ip" ]]; then
        print_warn "Не удалось определить IPv4 для домена ${domain}."
        return 1
    fi

    local server_ip
    server_ip=$(get_public_ipv4)

    if [[ -z "$server_ip" ]]; then
        print_warn "Не удалось определить внешний IPv4 сервера."
        return 1
    fi

    if [[ "$domain_ip" == "$server_ip" ]]; then
        return 0
    fi

    local cf_ranges
    cf_ranges=$(curl -s --fail --max-time 10 https://www.cloudflare.com/ips-v4 || true)
    if [[ -n "$cf_ranges" ]]; then
        while read -r cidr; do
            [[ -z "$cidr" ]] && continue
            if cidr_contains_ip "$domain_ip" "$cidr"; then
                if [[ "$allow_cf_proxy" == "true" ]]; then
                    return 0
                else
                    print_warn "Домен ${domain} проксируется Cloudflare (${domain_ip}). Для HTTP-01 выключите проксирование (DNS only)."
                    return 1
                fi
            fi
        done <<< "$cf_ranges"
    fi

    print_warn "Домен ${domain} указывает на ${domain_ip}, а сервер имеет IP ${server_ip}."
    return 1
}

certificate_exists() {
    local domain="$1"
    [[ -f "/etc/letsencrypt/live/${domain}/fullchain.pem" ]]
}

CRON_LOG="/var/log/certbot-renew.log"

ensure_cron_log() {
    local log_dir
    log_dir=$(dirname "$CRON_LOG")
    mkdir -p "$log_dir"
    touch "$CRON_LOG"
    chmod 600 "$CRON_LOG"
}

add_cron_rule() {
    local rule="$1"
    ensure_cron_log

    local logged_rule="${rule} >> ${CRON_LOG} 2>&1"
    local current_cron
    current_cron=$(crontab -l 2>/dev/null || true)

    if grep -Fxq "$logged_rule" <<< "$current_cron"; then
        return 0
    fi

    {
        [[ -n "$current_cron" ]] && printf "%s\n" "$current_cron"
        printf "%s\n" "$logged_rule"
    } | crontab -
}

setup_certbot_cron() {
    local certbot_bin
    certbot_bin=$(command -v certbot)
    if [[ -z "$certbot_bin" ]]; then
        print_warn "Не удалось определить путь к certbot. Пропускаю настройку cron."
        return 1
    fi

    local cron_command="$certbot_bin renew --quiet"
    local ufw_bin=""

    if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
        ufw_bin=$(command -v ufw)
        cron_command="$ufw_bin --force allow 80/tcp && $certbot_bin renew --quiet && $ufw_bin --force delete allow 80/tcp && $ufw_bin --force reload"
    fi

    local existing
    existing=$(crontab -l 2>/dev/null || true)

    if grep -q "$certbot_bin renew" <<< "$existing"; then
        if grep -Fq "$cron_command" <<< "$existing"; then
            print_info "Cron-задача для автоматического обновления сертификатов уже настроена."
            return 0
        fi

        print_warn "Найдена cron-задача с certbot renew, отличная от текущего шаблона. Обновляю конфигурацию."
        local filtered
        filtered=$(printf "%s\n" "$existing" | grep -v "$certbot_bin renew" || true)
        printf "%s\n" "$filtered" | crontab -
    fi

    add_cron_rule "0 5 * * 0 $cron_command"
    print_info "Добавлена cron-задача для автоматического обновления сертификатов (еженедельно в 05:00)."
}

declare -a DOMAINS=()
EMAIL=""
FORCE_MODE=false
SKIP_DOMAIN_CHECK=false
FORCE_RENEWAL=false
USE_STAGING=false
NON_INTERACTIVE=false

usage() {
    cat <<'EOF'
Использование: generate_letsencrypt_http.sh [опции]
  -d, --domain DOMAIN         Домен для сертификата (можно указывать несколько раз)
  -e, --email EMAIL           Email для регистрации в Let's Encrypt
      --force                 Не задавать вопросы и продолжать при предупреждениях
      --skip-domain-check     Пропустить проверку DNS -> IP
      --force-renewal         Принудительное обновление существующего сертификата
      --staging               Использовать тестовый эндпоинт Let's Encrypt
      --non-interactive       Не задавать вопросы (ошибки при несоответствии завершают скрипт)
  -h, --help                  Показать это сообщение
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -d|--domain)
            [[ $# -lt 2 ]] && die "Для опции $1 требуется значение."
            DOMAINS+=("$2")
            shift 2
            ;;
        -e|--email)
            [[ $# -lt 2 ]] && die "Для опции $1 требуется значение."
            EMAIL="$2"
            shift 2
            ;;
        --force)
            FORCE_MODE=true
            shift
            ;;
        --skip-domain-check)
            SKIP_DOMAIN_CHECK=true
            shift
            ;;
        --force-renewal)
            FORCE_RENEWAL=true
            shift
            ;;
        --staging)
            USE_STAGING=true
            shift
            ;;
        --non-interactive)
            NON_INTERACTIVE=true
            FORCE_MODE=true
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            die "Неизвестный параметр: $1"
            ;;
    esac
done

if [[ ${#DOMAINS[@]} -eq 0 ]]; then
    read -rp "$(echo -e "${COLOR_GREEN}[?]${COLOR_RESET} Укажите домен (например, example.com): ")" domain_input || exit 1
    [[ -z "$domain_input" ]] && die "Домен не указан."
    IFS=',' read -r -a DOMAINS <<< "$domain_input"
fi

if [[ -z "$EMAIL" ]]; then
    if $NON_INTERACTIVE; then
        print_warn "Email не указан, Certbot зарегистрирует аккаунт без email."
    else
        if ask_confirm "Указать email для Let's Encrypt уведомлений?" "n"; then
            read -rp "$(echo -e "${COLOR_GREEN}[?]${COLOR_RESET} Email: ")" EMAIL || exit 1
        fi
    fi
fi

check_root
check_os
ensure_dependencies

if command -v ufw >/dev/null 2>&1 && ! dpkg -s ufw >/dev/null 2>&1; then
    print_warn "Команда ufw доступна, но пакет не установлен корректно. Переустановите ufw при необходимости."
fi

declare -a sanitized_domains=()
declare -A seen_domains=()
for domain in "${DOMAINS[@]}"; do
    domain=${domain,,}
    domain=${domain## }
    domain=${domain%% }
    [[ -z "$domain" ]] && continue
    if [[ -z "${seen_domains[$domain]:-}" ]]; then
        sanitized_domains+=("$domain")
        seen_domains["$domain"]=1
    fi
done

if [[ ${#sanitized_domains[@]} -eq 0 ]]; then
    die "Нет валидных доменов для обработки."
fi

DOMAINS=("${sanitized_domains[@]}")

for domain in "${DOMAINS[@]}"; do
    if ! verify_domain "$domain" "$SKIP_DOMAIN_CHECK"; then
        if $FORCE_MODE; then
            print_warn "Продолжаем несмотря на предупреждения для домена ${domain}."
        else
            if ask_confirm "Продолжить для домена ${domain} несмотря на предупреждения?" "n"; then
                print_warn "Пропускаем дополнительные проверки для домена ${domain}."
            else
                die "Проверка домена ${domain} не пройдена."
            fi
        fi
    fi

    if certificate_exists "$domain" && ! $FORCE_RENEWAL; then
        if $FORCE_MODE; then
            print_warn "Сертификат для ${domain} уже существует и будет обновлён при необходимости."
        else
            if ! ask_confirm "Сертификат для ${domain} уже существует. Обновить/повторно выпустить?" "n"; then
                print_warn "Пропускаем домен ${domain}."
                DOMAINS=("${DOMAINS[@]/$domain}")
            fi
        fi
    fi
done

if [[ ${#DOMAINS[@]} -eq 0 ]]; then
    print_info "Нечего выдавать — завершаем."
    exit 0
fi

declare -a DOMAIN_ARGS=()
for domain in "${DOMAINS[@]}"; do
    DOMAIN_ARGS+=("-d" "$domain")
done

declare -a CERTBOT_ARGS=(
    "--agree-tos"
    "--standalone"
    "--preferred-challenges" "http"
    "--key-type" "ecdsa"
    "--elliptic-curve" "secp384r1"
    "--keep-until-expiring"
)

if [[ -n "$EMAIL" ]]; then
    CERTBOT_ARGS+=("--email" "$EMAIL")
else
    CERTBOT_ARGS+=("--register-unsafely-without-email")
fi

if $FORCE_RENEWAL; then
    CERTBOT_ARGS+=("--force-renewal")
fi

if $USE_STAGING; then
    CERTBOT_ARGS+=("--test-cert")
fi

UFW_TEMP_RULE_ADDED=false
cleanup() {
    if $UFW_TEMP_RULE_ADDED; then
        local ufw_bin
        ufw_bin=$(command -v ufw || true)
        if [[ -n "$ufw_bin" ]]; then
            "$ufw_bin" --force delete allow 80/tcp >/dev/null 2>&1 || true
            "$ufw_bin" --force reload >/dev/null 2>&1 || true
        fi
    fi
}
trap cleanup EXIT

if command -v ufw >/dev/null 2>&1; then
    if ufw status | grep -q "Status: active"; then
        if ! ufw status | grep -q "80/tcp"; then
            print_info "Временно открываем порт 80/tcp в UFW для HTTP-01."
            ufw --force allow 80/tcp comment 'ACME HTTP-01 (temporary)' >/dev/null
            UFW_TEMP_RULE_ADDED=true
        fi
    fi
fi

print_info "Запускаю certbot для доменов: ${DOMAINS[*]}"
if ! certbot certonly "${CERTBOT_ARGS[@]}" "${DOMAIN_ARGS[@]}"; then
    die "Не удалось выпустить сертификат."
fi

print_info "Сертификат успешно выпущен и сохранён в /etc/letsencrypt/live/<домен>/"

setup_certbot_cron

GENERATE
  chmod +x "$GEN_SCRIPT"
}

ensure_packages() {
  wait_for_apt
  info "Устанавливаю базовые пакеты"
  apt update -y
  apt install -y curl wget git nano htop net-tools ufw dnsutils ca-certificates
}

install_docker() {
  if ! command -v docker >/dev/null 2>&1; then
    info "Устанавливаю Docker"
    curl -fsSL https://get.docker.com | sh
    systemctl enable docker
    systemctl start docker
  fi
  info "Docker: $(docker --version)"
  info "Compose: $(docker compose version || true)"
}

open_firewall() {
  if command -v ufw >/dev/null 2>&1; then
    warn "Настраиваю UFW (если активен)"
    ufw allow 22/tcp || true
    ufw allow 80/tcp || true
    ufw allow 443/tcp || true
    ufw --force enable || true
  fi
}

download_bot_stack() {
  cd "$INSTALL_DIR"
  if [[ ! -f docker-compose.yml ]]; then
    info "Скачиваю docker-compose.yml бота"
    curl -fsSL "$BOT_COMPOSE_URL" -o docker-compose.yml
  else
    warn "docker-compose.yml уже существует — пропускаю загрузку"
  fi

  if [[ ! -f .env ]]; then
    info "Скачиваю .env"
    curl -fsSL "$ENV_URL" -o .env
  else
    warn ".env уже существует — пропускаю загрузку"
  fi
}

generate_secrets() {
  cd "$INSTALL_DIR"
  info "Генерирую секреты в .env"
  sed -i "s|^APP_CRYPT_KEY=.*|APP_CRYPT_KEY=$(openssl rand -base64 32 | tr -d '\n')|" .env
  sed -i "s|^BOT_SECRET_TOKEN=.*|BOT_SECRET_TOKEN=$(openssl rand -hex 64 | tr -d '\n')|" .env
  sed -i "s|^DATABASE_PASSWORD=.*|DATABASE_PASSWORD=$(openssl rand -hex 24 | tr -d '\n')|" .env
  sed -i "s|^REDIS_PASSWORD=.*|REDIS_PASSWORD=$(openssl rand -hex 24 | tr -d '\n')|" .env
}

write_env_values() {
  cd "$INSTALL_DIR"
  info "Записываю значения в .env"
  sed -i "s|^APP_DOMAIN=.*|APP_DOMAIN=${BOT_DOMAIN}|" .env
  sed -i "s|^REMNAWAVE_HOST=.*|REMNAWAVE_HOST=${REMNAWAVE_HOST}|" .env

  if [[ -n "$BOT_TOKEN" ]]; then
    sed -i "s|^BOT_TOKEN=.*|BOT_TOKEN=${BOT_TOKEN}|" .env
  fi
  if [[ -n "$BOT_DEV_ID" ]]; then
    sed -i "s|^BOT_DEV_ID=.*|BOT_DEV_ID=${BOT_DEV_ID}|" .env
  fi
  if [[ -n "$SUPPORT_USERNAME" ]]; then
    sed -i "s|^BOT_SUPPORT_USERNAME=.*|BOT_SUPPORT_USERNAME=${SUPPORT_USERNAME}|" .env
  fi
  if [[ -n "$BOT_MINI_APP_URL" ]]; then
    sed -i "s|^BOT_MINI_APP_URL=.*|BOT_MINI_APP_URL=${BOT_MINI_APP_URL}|" .env
  fi
  if [[ -n "$REMNAWAVE_TOKEN" ]]; then
    sed -i "s|^REMNAWAVE_TOKEN=.*|REMNAWAVE_TOKEN=${REMNAWAVE_TOKEN}|" .env
  fi
  if [[ -n "$REMNAWAVE_WEBHOOK_SECRET" ]]; then
    sed -i "s|^REMNAWAVE_WEBHOOK_SECRET=.*|REMNAWAVE_WEBHOOK_SECRET=${REMNAWAVE_WEBHOOK_SECRET}|" .env
  fi
  if [[ -n "$REMNAWAVE_COOKIE" ]]; then
    sed -i "s|^REMNAWAVE_COOKIE=.*|REMNAWAVE_COOKIE=${REMNAWAVE_COOKIE}|" .env
  fi
  if [[ -n "$REMNAWAVE_CADDY_TOKEN" ]]; then
    sed -i "s|^REMNAWAVE_CADDY_TOKEN=.*|REMNAWAVE_CADDY_TOKEN=${REMNAWAVE_CADDY_TOKEN}|" .env
  fi
}

make_network_external() {
  info "Создаю внешнюю сеть Docker: $NETWORK_NAME"
  docker network create "$NETWORK_NAME" >/dev/null 2>&1 || true

  info "Перевожу сеть в compose в external: true (ТОЛЬКО в блоке networks)"
  cd "$INSTALL_DIR"
  if grep -q '^volumes:' docker-compose.yml; then
    sed -i '/^networks:/,/^volumes:/ s/^\(\s*external:\s*\)false/\1true/' docker-compose.yml
  else
    sed -i '/^networks:/,$ s/^\(\s*external:\s*\)false/\1true/' docker-compose.yml
  fi
}

bot_up() {
  info "Запускаю стек бота"
  cd "$INSTALL_DIR"
  docker compose down || true
  docker compose up -d
  sleep 2
  docker compose ps
}

issue_cert() {
  write_generate_script
  if [[ ! -x "$GEN_SCRIPT" ]]; then
    err "Скрипт генерации сертификата отсутствует. Шаг пропущен."
    return 1
  fi

  info "Останавливаю возможный системный Nginx, чтобы освободить порт 80 для standalone"
  systemctl stop nginx 2>/dev/null || true

  local args=( --domain "$BOT_DOMAIN" )
  if [[ -n "$EMAIL_FOR_CERT" ]]; then
    args+=( --email "$EMAIL_FOR_CERT" )
  fi

  local extra_args=()
  if [[ "$USE_STAGING_CA" == "true" ]]; then
    extra_args+=( --staging )
  fi
  if [[ "$FORCE_RENEWAL" == "true" ]]; then
    extra_args+=( --force-renewal )
  fi

  $GEN_SCRIPT "${args[@]}" "${extra_args[@]}" || {
    err "Не удалось получить сертификат."
    return 1
  }

  info "Копирую сертификаты в $NGINX_DIR"
  mkdir -p "$NGINX_DIR"
  cp "/etc/letsencrypt/live/${BOT_DOMAIN}/fullchain.pem" "$NGINX_DIR/fullchain.pem"
  cp "/etc/letsencrypt/live/${BOT_DOMAIN}/privkey.pem"   "$NGINX_DIR/privkey.key"
  chmod 600 "$NGINX_DIR/privkey.key"
}

write_nginx_config() {
  info "Создаю nginx.conf"
  cat > "$NGINX_DIR/nginx.conf" <<'NGINXCONF'
upstream remnashop_backend {
    server remnashop:5000;
}

server {
    listen 443 ssl http2 reuseport;
    listen [::]:443 ssl http2 reuseport;
    server_name __DOMAIN__;

    location /api/v1 {
        proxy_http_version 1.1;
        proxy_pass http://remnashop_backend;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }

    location /health {
        proxy_pass http://remnashop_backend;
        access_log off;
    }

    ssl_protocols               TLSv1.2 TLSv1.3;
    ssl_ciphers                 ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305:DHE-RSA-AES128-GCM-SHA256:DHE-RSA-AES256-GCM-SHA384:DHE-RSA-CHACHA20-POLY1305;
    ssl_session_timeout         1d;
    ssl_session_cache           shared:MozSSL:10m;
    ssl_session_tickets         off;
    ssl_certificate             "/etc/nginx/ssl/fullchain.pem";
    ssl_certificate_key         "/etc/nginx/ssl/privkey.key";
    ssl_trusted_certificate     "/etc/nginx/ssl/fullchain.pem";

    ssl_stapling                on;
    ssl_stapling_verify         on;
    resolver                    1.1.1.1 1.0.0.1 8.8.8.8 8.8.4.4 valid=60s;
    resolver_timeout            2s;

    gzip on;
    gzip_vary on;
    gzip_proxied any;
    gzip_comp_level 6;
    gzip_buffers 16 8k;
    gzip_http_version 1.1;
    gzip_min_length 256;
    gzip_types
        application/atom+xml
        application/geo+json
        application/javascript
        application/x-javascript
        application/json
        application/ld+json
        application/manifest+json
        application/rdf+xml
        application/rss+xml
        application/xhtml+xml
        application/xml
        font/eot
        font/otf
        font/ttf
        image/svg+xml
        text/css
        text/javascript
        text/plain
        text/xml;
}

server {
    listen 443 ssl default_server;
    listen [::]:443 ssl default_server;
    server_name _;
    ssl_reject_handshake on;
}
NGINXCONF

  sed -i "s/__DOMAIN__/${BOT_DOMAIN}/g" "$NGINX_DIR/nginx.conf"
}

write_nginx_compose() {
  info "Создаю docker-compose.yml для Nginx"
  cat > "$NGINX_DIR/docker-compose.yml" <<'YAML'
services:
  remnashop-nginx:
    image: nginx:1.28
    container_name: remnashop-nginx
    hostname: remnashop-nginx
    restart: unless-stopped
    volumes:
      - ./nginx.conf:/etc/nginx/conf.d/default.conf:ro
      - ./fullchain.pem:/etc/nginx/ssl/fullchain.pem:ro
      - ./privkey.key:/etc/nginx/ssl/privkey.key:ro
    ports:
      - "0.0.0.0:443:443"
    networks:
      - remnawave-network

networks:
  remnawave-network:
    name: remnawave-network
    driver: bridge
    external: true
YAML
}

nginx_up() {
  info "Запускаю контейнер Nginx"
  cd "$NGINX_DIR"
  docker compose down || true
  docker compose up -d
  sleep 2
  docker compose ps
}

checks() {
  if [[ -z "$BOT_DOMAIN" ]]; then
    BOT_DOMAIN="$(ask "Введите домен бота для проверки health: ")"
    if [[ -z "$BOT_DOMAIN" ]]; then
      warn "Домен не указан, пропускаю проверку health"
      return
    fi
  fi

  info "Проверка health через домен"
  set +e
  curl -I "https://${BOT_DOMAIN}/health"
  set -e

  if [[ -n "$BOT_TOKEN" ]]; then
    info "Проверка Telegram webhook"
    curl -s "https://api.telegram.org/bot${BOT_TOKEN}/getWebhookInfo" | sed 's/\\\//\//g'
    echo
  fi
}

collect_inputs() {
  info "Ввод параметров (можно оставить пустым и заполнить позже в .env)"

  local input

  input="$(ask "Домен бота (например, webhook.example.com) [${BOT_DOMAIN:-<не задан>}]: ")"
  if [[ -n "$input" ]]; then BOT_DOMAIN="$input"; fi

  input="$(ask "Telegram BOT_TOKEN (BotFather) [${BOT_TOKEN:-<не задан>}]: ")"
  if [[ -n "$input" ]]; then BOT_TOKEN="$input"; fi

  input="$(ask "BOT_DEV_ID (ваш Telegram ID) [${BOT_DEV_ID:-<не задан>}]: ")"
  if [[ -n "$input" ]]; then BOT_DEV_ID="$input"; fi

  input="$(ask "Имя поддержки без @ (BOT_SUPPORT_USERNAME) [${SUPPORT_USERNAME:-<не задан>}]: ")"
  if [[ -n "$input" ]]; then SUPPORT_USERNAME="$input"; fi

  input="$(ask "URL мини-приложения (BOT_MINI_APP_URL) [${BOT_MINI_APP_URL:-<не задан>}]: ")"
  if [[ -n "$input" ]]; then BOT_MINI_APP_URL="$input"; fi

  input="$(ask "Домен панели Remnawave (REMNAWAVE_HOST) [${REMNAWAVE_HOST:-<не задан>}]: ")"
  if [[ -n "$input" ]]; then REMNAWAVE_HOST="$input"; fi

  input="$(ask "REMNAWAVE_TOKEN [${REMNAWAVE_TOKEN:-<не задан>}]: ")"
  if [[ -n "$input" ]]; then REMNAWAVE_TOKEN="$input"; fi

  input="$(ask "REMNAWAVE_WEBHOOK_SECRET [${REMNAWAVE_WEBHOOK_SECRET:-<не задан>}]: ")"
  if [[ -n "$input" ]]; then REMNAWAVE_WEBHOOK_SECRET="$input"; fi

  input="$(ask "REMNAWAVE_COOKIE (формат name=value) [${REMNAWAVE_COOKIE:-<не задан>}]: ")"
  if [[ -n "$input" ]]; then REMNAWAVE_COOKIE="$input"; fi

  input="$(ask "REMNAWAVE_CADDY_TOKEN [${REMNAWAVE_CADDY_TOKEN:-<не задан>}]: ")"
  if [[ -n "$input" ]]; then REMNAWAVE_CADDY_TOKEN="$input"; fi
}

# ========= Меню =========
menu() {
  clear
  echo -e "${COLOR_GREEN}Remnashop Bot Installer${COLOR_RESET}"
  echo
  echo "1) Установить зависимости (apt + Docker + UFW)"
  echo "2) Развернуть бота (скачать compose/.env, секреты, сеть external, запуск)"
  echo "3) Получить/обновить сертификат (standalone certbot)"
  echo "4) Развернуть контейнерный Nginx (конфиг и docker-compose)"
  echo "5) Проверки (health, Telegram webhook)"
  echo "6) Перезапустить все контейнеры"
  echo "0) Выход"

  read -rp "Выберите пункт: " choice || true
  case "${choice:-}" in
    1)
      ensure_packages
      open_firewall
      install_docker
      ;;
    2)
      ensure_dirs
      download_bot_stack
      generate_secrets
      collect_inputs
      while [[ -z "$BOT_DOMAIN" ]]; do
        BOT_DOMAIN="$(ask "Домен бота (обязателен): ")"
      done
      write_env_values
      make_network_external
      bot_up
      ;;
    3)
      if [[ -z "$BOT_DOMAIN" ]]; then
        BOT_DOMAIN="$(ask "Домен бота для сертификата: ")"
      fi
      if [[ -z "$EMAIL_FOR_CERT" ]]; then
        EMAIL_FOR_CERT="$(ask "Email для сертификата (можно пусто): ")"
      fi
      issue_cert || true
      ;;
    4)
      if [[ ! -f "$NGINX_DIR/fullchain.pem" || ! -f "$NGINX_DIR/privkey.key" ]]; then
        warn "Нет сертификатов в $NGINX_DIR. Сначала выполните пункт 3."
      fi
      write_nginx_config
      write_nginx_compose
      nginx_up
      ;;
    5)
      checks
      ;;
    6)
      info "Перезапускаю бот и Nginx"
      cd "$INSTALL_DIR"
      docker compose restart || true
      cd "$NGINX_DIR" 2>/dev/null && docker compose restart || true
      ;;
    0)
      info "Выход"
      exit 0
      ;;
    *)
      warn "Неизвестный пункт"
      ;;
  esac
  pause
}

main() {
  require_root
  while true; do
    menu
  done
}

main "$@"


