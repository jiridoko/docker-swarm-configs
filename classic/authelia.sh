#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

sudo install -d -m 0700 -o root -g root /mnt/docker/authelia

sudo tee /mnt/docker/authelia/configuration.yml >/dev/null << "CFG"
---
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
  display_name: 'Sellerdale'
  attestation_conveyance_preference: 'none'
  timeout: '60s'
  selection_criteria:
    attachment: ''
    discoverability: 'required'
    user_verification: 'required'

authentication_backend:
  password_reset:
    disable: false
  file:
    path: '/config/users_database.yml'
    watch: true

regulation:
  max_retries: 5
  find_time: '2m'
  ban_time: '5m'

session:
  name: 'authelia_session'
  same_site: 'lax'
  inactivity: '7d'
  expiration: '12h'
  remember_me: '30d'
  cookies:
    - domain: 'sellerdale.com'
      authelia_url: 'https://auth.sellerdale.com'
      default_redirection_url: 'https://opencode.sellerdale.com'

storage:
  local:
    path: '/config/db.sqlite3'

notifier:
  disable_startup_check: false
  smtp:
    address: 'submission://smtp.gmail.com:587'
    identifier: 'auth.sellerdale.com'
    username: 'jiri@dokoupil.cz'
    sender: '"Sellerdale Auth" <jiri@dokoupil.cz>'
    subject: '[Sellerdale Auth] {title}'
    startup_check_address: 'jiri@dokoupil.co.uk'

definitions:
  network:
    trusted_lan_vpn:
      - '10.85.0.0/24'
      - '2a10:d582:3e22:0::/64'
      - '10.86.0.0/24'
      - '192.168.8.0/24'

access_control:
  default_policy: 'deny'
  rules:
    - domain: 'opencode.sellerdale.com'
      policy: 'one_factor'
      networks:
        - 'trusted_lan_vpn'
      subject:
        - 'user:jiri'
    - domain: '*.sellerdale.com'
      policy: 'two_factor'
      networks:
        - 'trusted_lan_vpn'
      subject:
        - 'user:jiri'
CFG
sudo chmod 0600 /mnt/docker/authelia/configuration.yml

# Seed users_database.yml once from Infisical (/ansible/ROOT_PASSWORD_HASH); Authelia owns it afterwards.
if ! sudo test -f /mnt/docker/authelia/users_database.yml; then
	pw_hash="$(infisical-secret /ansible ROOT_PASSWORD_HASH)"
	python3 -c "import sys
h = sys.stdin.read().strip()
assert h.startswith(\"\$6\$\"), \"unexpected password hash prefix\"
sys.stdout.write(\"---\nusers:\n  jiri:\n    disabled: false\n    displayname: 'Jiri Dokoupil'\n    password: '\" + h + \"'\n    email: 'jiri@dokoupil.co.uk'\n    groups:\n      - 'admins'\n\")
" <<< "$pw_hash" | sudo tee /mnt/docker/authelia/users_database.yml >/dev/null
	sudo chmod 0600 /mnt/docker/authelia/users_database.yml
	unset pw_hash
fi

infisical_swarm_secret() {
	local prefix=$1 folder=$2 key=$3 value name
	value="$(infisical-secret "$folder" "$key")"
	name="${prefix}_$(printf '%s' "$value" | sha256sum | cut -c1-12)"
	if ! docker secret inspect "$name" >/dev/null 2>&1; then
		printf '%s' "$value" | docker secret create "$name" - >/dev/null
	fi
	echo "$name"
}

for internal_secret in authelia_jwt_secret authelia_session_secret authelia_storage_encryption_key; do
	if ! docker secret inspect "$internal_secret" >/dev/null 2>&1; then
		openssl rand -hex 32 | tr -d '\n' | docker secret create "$internal_secret" - >/dev/null
	fi
done

AUTHELIA_GMAIL_SECRET="$(infisical_swarm_secret authelia_gmail /email GMAIL_APP_PASSWORD)"
export AUTHELIA_GMAIL_SECRET

docker stack deploy authelia -c authelia.yml --prune

for s in $(docker secret ls --format '{{.Name}}' | grep -E '^authelia_gmail_' |
	grep -vx -e "$AUTHELIA_GMAIL_SECRET"); do
	docker secret rm "$s" >/dev/null 2>&1 || true
done
