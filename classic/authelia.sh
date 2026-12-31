#!/bin/bash
# Usage:
#   ./authelia.sh               # Normal mode: uses LLDAP authentication backend
#   ./authelia.sh --breakglass  # Emergency break-glass mode: uses local /config/users_database.yml if LLDAP is down
set -euo pipefail
cd "$(dirname "$0")"

AUTH_MODE="ldap"
if [ "${1:-}" = "--breakglass" ]; then
	AUTH_MODE="file"
	echo "WARNING: Deploying Authelia in BREAK-GLASS mode (local users_database.yml backend)"
fi

sudo install -d -m 0700 -o root -g root /mnt/docker/authelia
# redis:7-alpine runs as uid/gid 999; its /data is the bind-mounted AOF directory.
sudo install -d -m 0700 -o 999 -g 999 /mnt/docker/authelia/redis
sudo install -d -m 0700 -o root -g root /mnt/docker/lldap/.breakglass

if ! docker network inspect authelia_net >/dev/null 2>&1; then
	docker network create --driver overlay --attachable authelia_net >/dev/null
fi

# Ensure Grafana OIDC client secret & its PBKDF2 digest exist once (shared with prometheus.sh for Grafana)
GRAFANA_SECRET_FILE="/mnt/docker/lldap/.breakglass/grafana_oidc_client_secret"
GRAFANA_HASH_FILE="/mnt/docker/lldap/.breakglass/grafana_oidc_client_secret.hash"
if ! sudo test -s "$GRAFANA_SECRET_FILE" || ! sudo test -s "$GRAFANA_HASH_FILE"; then
	raw_sec="$(openssl rand -hex 32)"
	printf "%s" "$raw_sec" | sudo tee "$GRAFANA_SECRET_FILE" >/dev/null
	sudo chmod 0600 "$GRAFANA_SECRET_FILE"
	hash_line="$(docker run --rm authelia/authelia:4.39 authelia crypto hash generate pbkdf2 --variant sha512 --password "$raw_sec" | awk '/^Digest:/ {print $2}')"
	printf "%s" "$hash_line" | sudo tee "$GRAFANA_HASH_FILE" >/dev/null
	sudo chmod 0600 "$GRAFANA_HASH_FILE"
	unset raw_sec hash_line
fi
if ! docker secret inspect grafana_oidc_client_secret >/dev/null 2>&1; then
	sudo cat "$GRAFANA_SECRET_FILE" | docker secret create grafana_oidc_client_secret - >/dev/null
fi
GRAFANA_OIDC_HASH="$(sudo cat "$GRAFANA_HASH_FILE")"

# Ensure Jenkins OIDC client secret & its PBKDF2 digest exist once
JENKINS_SECRET_FILE="/mnt/docker/lldap/.breakglass/jenkins_oidc_client_secret"
JENKINS_HASH_FILE="/mnt/docker/lldap/.breakglass/jenkins_oidc_client_secret.hash"
if ! sudo test -s "$JENKINS_SECRET_FILE" || ! sudo test -s "$JENKINS_HASH_FILE"; then
	raw_sec="$(openssl rand -hex 32)"
	printf "%s" "$raw_sec" | sudo tee "$JENKINS_SECRET_FILE" >/dev/null
	sudo chmod 0600 "$JENKINS_SECRET_FILE"
	hash_line="$(docker run --rm authelia/authelia:4.39 authelia crypto hash generate pbkdf2 --variant sha512 --password "$raw_sec" | awk '/^Digest:/ {print $2}')"
	printf "%s" "$hash_line" | sudo tee "$JENKINS_HASH_FILE" >/dev/null
	sudo chmod 0600 "$JENKINS_HASH_FILE"
	unset raw_sec hash_line
fi
JENKINS_OIDC_HASH="$(sudo cat "$JENKINS_HASH_FILE")"

sudo python3 - "$AUTH_MODE" "$GRAFANA_OIDC_HASH" "$JENKINS_OIDC_HASH" << 'PY'
import os, sys

auth_mode, grafana_hash, jenkins_hash = sys.argv[1], sys.argv[2], sys.argv[3]

if auth_mode == "ldap":
    auth_backend = """authentication_backend:
  password_reset:
    disable: false
  refresh_interval: '1m'
  ldap:
    implementation: 'lldap'
    address: 'ldap://lldap_lldap:3890'
    base_dn: 'DC=sellerdale,DC=com'
    user: 'UID=authelia,OU=people,DC=sellerdale,DC=com'"""
else:
    auth_backend = """authentication_backend:
  password_reset:
    disable: false
  file:
    path: '/config/users_database.yml'
    watch: true"""

cfg = f"""---
theme: 'auto'

server:
  address: 'tcp://0.0.0.0:9091/'
  endpoints:
    authz:
      forward-auth:
        implementation: 'ForwardAuth'

log:
  level: 'info'

totp:
  disable: false
  issuer: 'sellerdale.com'

webauthn:
  disable: false
  enable_passkey_login: true
  experimental_enable_passkey_uv_two_factors: true
  experimental_enable_passkey_upgrade: true
  display_name: 'Sellerdale'
  attestation_conveyance_preference: 'none'
  timeout: '60s'
  selection_criteria:
    attachment: ''
    discoverability: 'required'
    user_verification: 'required'

{auth_backend}

regulation:
  max_retries: 5
  find_time: '2m'
  ban_time: '5m'

session:
  name: 'authelia_session'
  same_site: 'lax'
  inactivity: '7d'
  expiration: '24h'
  remember_me: '30d'
  cookies:
    - domain: 'sellerdale.com'
      authelia_url: 'https://auth.sellerdale.com'
      default_redirection_url: 'https://homepage.sellerdale.com'
  redis:
    host: 'redis'
    port: 6379

storage:
  local:
    path: '/config/db.sqlite3'

notifier:
  # SMTP/WAN must not be able to crash Authelia during a host boot.
  disable_startup_check: true
  smtp:
    address: 'submission://smtp.gmail.com:587'
    identifier: 'auth.sellerdale.com'
    username: 'jiri@dokoupil.cz'
    sender: '"Sellerdale Auth" <jiri@dokoupil.cz>'
    subject: '[Sellerdale Auth] {{title}}'
    startup_check_address: 'jiri@dokoupil.co.uk'

definitions:
  network:
    trusted_lan_vpn:
      - '10.85.0.0/24'
      - '2a10:d582:3e22:0::/64'
      - '10.86.0.0/24'
      - '192.168.8.0/24'
      - '172.18.0.0/16'
      - 'fd00:172:18::/64'

access_control:
  default_policy: 'deny'
  rules:
    # 1. Torrent UI: admins + torrents group
    - domain:
        - 'transmission.sellerdale.com'
      policy: 'two_factor'
      networks:
        - 'trusted_lan_vpn'
      subject:
        - 'group:admins'
        - 'group:torrents'

    # 2. Monitoring & Logs UIs: admins + monitoring group
    #    Allow Home Assistant OS (10.85.0.55 / IPv6) to POST device_alert dispatches to Alertmanager API
    - domain:
        - 'alertmanager.sellerdale.com'
      resources:
        - '^/api/v2/alerts$'
      methods:
        - 'POST'
      policy: 'bypass'
      networks:
        - '10.85.0.55/32'
        - '2a10:d582:3e22:0:c888:f237:a91f:1887/128'

    #    Home Assistant's UniFi and Moonraker integrations call these hosts as API clients
    - domain:
        - 'unifi.sellerdale.com'
        - 'a10.sellerdale.com'
      policy: 'bypass'
      networks:
        - '10.85.0.55/32'
        - '2a10:d582:3e22:0:c888:f237:a91f:1887/128'

    - domain:
        - 'prometheus.sellerdale.com'
        - 'alertmanager.sellerdale.com'
        - 'victoriametrics.sellerdale.com'
        - 'logs.sellerdale.com'
      policy: 'two_factor'
      networks:
        - 'trusted_lan_vpn'
      subject:
        - 'group:admins'
        - 'group:monitoring'

    # 3. Admin, User Management (LLDAP), OpenCode & Infra/Device UIs: admins only
    - domain:
        - 'opencode.sellerdale.com'
        - 'users.sellerdale.com'
        - 'traefik.sellerdale.com'
        - 'grafana-image-renderer.sellerdale.com'
        - 'esphome.sellerdale.com'
        - 'unifi.sellerdale.com'
        - 'unraid.sellerdale.com'
        - 'unraid-icons.sellerdale.com'
        - 'cisco-switch.sellerdale.com'
        - 'zyxel-switch.sellerdale.com'
        - 'pdu.sellerdale.com'
        - 'printer.sellerdale.com'
        - 'phone.sellerdale.com'
        - 'shelly.sellerdale.com'
        - 'ebus.sellerdale.com'
        - 'a10.sellerdale.com'
        - 'hypercube.sellerdale.com'
        - 'panel.sellerdale.com'
        - 'dvr.sellerdale.com'
        - '*.sellerdale.com'
      policy: 'two_factor'
      networks:
        - 'trusted_lan_vpn'
      subject:
        - 'group:admins'

identity_providers:
  oidc:
    jwks:
      - key: {{{{ secret "/run/secrets/authelia_oidc_jwks_key" | mindent 10 "|" | msquote }}}}
    claims_policies:
      grafana:
        id_token:
          - 'email'
          - 'name'
          - 'groups'
          - 'preferred_username'
    authorization_policies:
      homeassistant_policy:
        default_policy: 'deny'
        rules:
          - policy: 'two_factor'
            subject:
              - 'group:admins'
              - 'group:ha_admins'
              - 'group:ha_users'
      grafana_policy:
        default_policy: 'deny'
        rules:
          - policy: 'two_factor'
            subject:
              - 'group:admins'
              - 'group:grafana_editors'
              - 'group:grafana_viewers'
      jenkins_policy:
        default_policy: 'deny'
        rules:
          - policy: 'two_factor'
            subject:
              - 'group:admins'
    clients:
      - client_id: 'homeassistant'
        client_name: 'Home Assistant'
        public: true
        authorization_policy: 'homeassistant_policy'
        consent_mode: 'implicit'
        require_pkce: true
        pkce_challenge_method: 'S256'
        redirect_uris:
          - 'https://home.sellerdale.com/auth/oidc/callback'
        scopes:
          - 'openid'
          - 'profile'
          - 'groups'
          - 'offline_access'
        response_types:
          - 'code'
        grant_types:
          - 'authorization_code'
          - 'refresh_token'
        token_endpoint_auth_method: 'none'

      - client_id: 'grafana'
        client_name: 'Grafana'
        client_secret: '{grafana_hash}'
        public: false
        authorization_policy: 'grafana_policy'
        claims_policy: 'grafana'
        consent_mode: 'implicit'
        require_pkce: true
        pkce_challenge_method: 'S256'
        redirect_uris:
          - 'https://grafana.sellerdale.com/login/generic_oauth'
        scopes:
          - 'openid'
          - 'profile'
          - 'groups'
          - 'email'
        response_types:
          - 'code'
        grant_types:
          - 'authorization_code'
        access_token_signed_response_alg: 'none'
        userinfo_signed_response_alg: 'none'
        token_endpoint_auth_method: 'client_secret_basic'

      - client_id: 'jenkins'
        client_name: 'Jenkins'
        client_secret: '{jenkins_hash}'
        public: false
        authorization_policy: 'jenkins_policy'
        claims_policy: 'grafana'
        consent_mode: 'implicit'
        require_pkce: true
        pkce_challenge_method: 'S256'
        redirect_uris:
          - 'https://jenkins.sellerdale.com/securityRealm/finishLogin'
        scopes:
          - 'openid'
          - 'profile'
          - 'groups'
          - 'email'
        response_types:
          - 'code'
        grant_types:
          - 'authorization_code'
        access_token_signed_response_alg: 'none'
        userinfo_signed_response_alg: 'none'
        token_endpoint_auth_method: 'client_secret_basic'
"""

out = "/mnt/docker/authelia/configuration.yml"
with open(out, "w") as f:
    f.write(cfg)
os.chmod(out, 0o600)
PY

# Keep users_database.yml seeded (with RBAC groups) as break-glass fallback for ./authelia.sh --breakglass
if ! sudo test -f /mnt/docker/authelia/users_database.yml; then
	pw_hash="$(infisical-secret /ansible ROOT_PASSWORD_HASH)"
	python3 -c "import sys
h = sys.stdin.read().strip()
assert h.startswith(\"\$6\$\"), \"unexpected password hash prefix\"
sys.stdout.write(\"---\nusers:\n  jiri:\n    disabled: false\n    displayname: 'Jiri Dokoupil'\n    password: '\" + h + \"'\n    email: 'jiri@dokoupil.co.uk'\n    groups:\n      - 'admins'\n      - 'torrents'\n      - 'monitoring'\n      - 'ha_admins'\n\")
" <<< "$pw_hash" | sudo tee /mnt/docker/authelia/users_database.yml >/dev/null
	sudo chmod 0600 /mnt/docker/authelia/users_database.yml
	unset pw_hash
fi

infisical_swarm_secret() {
	local prefix=$1 folder=$2 key=$3 value name
	value="$(infisical-secret "$folder" "$key")" && [ -n "$value" ] || return 1
	name="${prefix}_$(printf '%s' "$value" | sha256sum | cut -c1-12)"
	if ! docker secret inspect "$name" >/dev/null 2>&1; then
		printf '%s' "$value" | docker secret create "$name" - >/dev/null
	fi
	echo "$name"
}

for internal_secret in authelia_jwt_secret authelia_session_secret authelia_storage_encryption_key authelia_oidc_hmac_secret; do
	if ! docker secret inspect "$internal_secret" >/dev/null 2>&1; then
		openssl rand -hex 32 | tr -d '\n' | docker secret create "$internal_secret" - >/dev/null
	fi
done

if ! docker secret inspect authelia_oidc_jwks_key >/dev/null 2>&1; then
	JWKS_BACKUP="/mnt/docker/lldap/.breakglass/authelia_oidc_jwks_key.pem"
	if ! sudo test -s "$JWKS_BACKUP"; then
		openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:4096 2>/dev/null | sudo tee "$JWKS_BACKUP" >/dev/null
		sudo chmod 0600 "$JWKS_BACKUP"
	fi
	sudo cat "$JWKS_BACKUP" | docker secret create authelia_oidc_jwks_key - >/dev/null
fi

if ! docker secret inspect authelia_ldap_password >/dev/null 2>&1; then
	sudo cat /mnt/docker/lldap/.breakglass/authelia_ldap_password | docker secret create authelia_ldap_password - >/dev/null
fi

# Redis session-store password: persisted on disk so redeploys keep the same secret.
REDIS_PASSWORD_FILE="/mnt/docker/lldap/.breakglass/authelia_redis_password"
if ! sudo test -s "$REDIS_PASSWORD_FILE"; then
	openssl rand -hex 32 | sudo tee "$REDIS_PASSWORD_FILE" >/dev/null
	sudo chmod 0600 "$REDIS_PASSWORD_FILE"
fi
if ! docker secret inspect authelia_redis_password >/dev/null 2>&1; then
	sudo cat "$REDIS_PASSWORD_FILE" | docker secret create authelia_redis_password - >/dev/null
fi

if ! AUTHELIA_GMAIL_SECRET="$(infisical_swarm_secret authelia_gmail /email GMAIL_APP_PASSWORD)"; then
	# Break-glass must work while Infisical is down: keep the secret the service already uses
	[ "$AUTH_MODE" = "file" ] || exit 1
	AUTHELIA_GMAIL_SECRET="$(docker secret ls --format '{{.Name}}' | grep -E '^authelia_gmail_' | head -n1)"
	[ -n "$AUTHELIA_GMAIL_SECRET" ] || { echo "no existing authelia_gmail secret to fall back to" >&2; exit 1; }
fi
export AUTHELIA_GMAIL_SECRET

# Authelia refuses to start with LDAP settings next to the file backend
if [ "$AUTH_MODE" = "ldap" ]; then
	AUTHELIA_BACKEND_ENV="AUTHELIA_AUTHENTICATION_BACKEND_LDAP_PASSWORD_FILE=/run/secrets/authelia_ldap_password"
else
	AUTHELIA_BACKEND_ENV="AUTH_MODE=breakglass"
fi
# Changes with the config, so stack deploy restarts Authelia when needed
AUTHELIA_CONFIG_SHA="$(sudo sha256sum /mnt/docker/authelia/configuration.yml | cut -c1-12)"
export AUTHELIA_BACKEND_ENV AUTHELIA_CONFIG_SHA

docker stack deploy authelia -c authelia.yml --prune

for s in $(docker secret ls --format '{{.Name}}' | grep -E '^authelia_gmail_' |
	grep -vx -e "$AUTHELIA_GMAIL_SECRET"); do
	docker secret rm "$s" >/dev/null 2>&1 || true
done
