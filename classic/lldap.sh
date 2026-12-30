#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

sudo install -d -m 0700 -o root -g root /mnt/docker/lldap
sudo install -d -m 0700 -o root -g root /mnt/docker/lldap/.breakglass

if ! docker network inspect authelia_net >/dev/null 2>&1; then
	docker network create --driver overlay --attachable authelia_net >/dev/null
fi

ensure_secret_with_backup() {
	local name=$1 backup_file="/mnt/docker/lldap/.breakglass/$1" val
	if ! docker secret inspect "$name" >/dev/null 2>&1; then
		if sudo test -s "$backup_file"; then
			sudo cat "$backup_file" | docker secret create "$name" - >/dev/null
		else
			val="$(openssl rand -hex 24)"
			printf "%s" "$val" | sudo tee "$backup_file" >/dev/null
			sudo chmod 0600 "$backup_file"
			printf "%s" "$val" | docker secret create "$name" - >/dev/null
		fi
	elif ! sudo test -s "$backup_file"; then
		# Secret exists in Swarm; keep existing file if present
		true
	fi
}

ensure_secret_with_backup lldap_jwt_secret
ensure_secret_with_backup lldap_key_seed
ensure_secret_with_backup lldap_admin_password
ensure_secret_with_backup authelia_ldap_password

docker stack deploy lldap -c lldap.yml --prune

echo "Waiting for LLDAP container..."
for _ in $(seq 1 30); do
	CID="$(docker ps -q -f name=lldap_lldap | head -n1 || true)"
	if [ -n "$CID" ] && docker exec "$CID" /app/lldap healthcheck >/dev/null 2>&1; then
		break
	fi
	sleep 2
done

CID="$(docker ps -q -f name=lldap_lldap | head -n1)"
[ -n "$CID" ] || { echo "LLDAP container did not start" >&2; exit 1; }

sudo python3 - "$CID" << "PY"
import json, os, secrets, subprocess, sys

cid = sys.argv[1]
with open("/mnt/docker/lldap/.breakglass/lldap_admin_password") as f:
    admin_pw = f.read().strip()
with open("/mnt/docker/lldap/.breakglass/authelia_ldap_password") as f:
    authelia_pw = f.read().strip()

def container_post(path, payload, token=None):
    cmd = ["docker", "exec", "-i", cid, "curl", "-fsS", "-X", "POST",
           f"http://127.0.0.1:17170{path}", "-H", "Content-Type: application/json", "--data-binary", "@-"]
    if token:
        cmd.extend(["-H", f"Authorization: Bearer {token}"])
    res = subprocess.check_output(cmd, input=json.dumps(payload).encode())
    return json.loads(res)

token = container_post("/auth/simple/login", {"username": "admin", "password": admin_pw})["token"]

def gql(query, variables=None):
    out = container_post("/api/graphql", {"query": query, "variables": variables or {}}, token=token)
    if out.get("errors"):
        raise RuntimeError(str(out["errors"]))
    return out["data"]

groups = {g["displayName"]: g["id"] for g in gql("query { groups { id displayName } }")["groups"]}
wanted_groups = [
    "admins",
    "torrents",
    "monitoring",
    "ha_admins",
    "ha_users",
    "grafana_editors",
    "grafana_viewers",
]
for gname in wanted_groups:
    if gname not in groups:
        created = gql("mutation($n: String!) { createGroup(name: $n) { id displayName } }", {"n": gname})["createGroup"]
        groups[gname] = created["id"]
        print(f"Created group: {gname}")

users = {u["id"] for u in gql("query { users { id } }")["users"]}
admin_info = gql("query($id: String!) { user(userId: $id) { email } }", {"id": "admin"})["user"]
if admin_info["email"].lower() == "jiri@dokoupil.co.uk":
    gql("mutation($u: UpdateUserInput!) { updateUser(user: $u) { ok } }", {"u": {"id": "admin", "email": "admin@sellerdale.com"}})

def ensure_user(uid, email, display, first, last, member_groups, initial_pw=None, always_set_pw=False):
    is_new = uid not in users
    if is_new:
        gql(
            "mutation($u: CreateUserInput!) { createUser(user: $u) { id } }",
            {"u": {"id": uid, "email": email, "displayName": display, "firstName": first, "lastName": last}},
        )
        users.add(uid)
        print(f"Created user: {uid}")
    if initial_pw and (is_new or always_set_pw):
        subprocess.run(
            ["docker", "exec", "-e", f"LLDAP_USER_PASSWORD={initial_pw}", cid,
             "/app/lldap_set_password", "--base-url", "http://127.0.0.1:17170", "--token", token, "--username", uid],
            check=True,
            stdout=subprocess.DEVNULL,
        )
    if is_new or uid == "authelia":
        cur_groups = {
            g["displayName"]
            for g in gql("query($id: String!) { user(userId: $id) { groups { displayName } } }", {"id": uid})["user"]["groups"]
        }
        for gname in member_groups:
            if gname not in cur_groups:
                gql("mutation($u: String!, $g: Int!) { addUserToGroup(userId: $u, groupId: $g) { ok } }", {"u": uid, "g": groups[gname]})

ensure_user(
    "authelia",
    "authelia@sellerdale.com",
    "Authelia Service",
    "Authelia",
    "Service",
    ["lldap_password_manager"],
    initial_pw=authelia_pw,
    always_set_pw=True,
)

jiri_pw_file = "/mnt/docker/lldap/.breakglass/jiri_initial_password"
if os.path.exists(jiri_pw_file):
    with open(jiri_pw_file) as f:
        jiri_pw = f.read().strip()
else:
    jiri_pw = secrets.token_urlsafe(20)
    with open(jiri_pw_file, "w") as f:
        f.write(jiri_pw)
    os.chmod(jiri_pw_file, 0o600)

ensure_user(
    "jiri",
    "jiri@dokoupil.co.uk",
    "Jiri Dokoupil",
    "Jiri",
    "Dokoupil",
    ["lldap_admin", "admins", "torrents", "monitoring", "ha_admins"],
    initial_pw=jiri_pw,
)
ensure_user("lenka", "lenka@sellerdale.local", "Lenka", "Lenka", "", ["ha_admins"])
ensure_user("lizzie", "lizzie@lizziedokoupil.com", "Lizzie Dokoupil", "Lizzie", "Dokoupil", ["ha_users"])
ensure_user("ben", "ben@sellerdale.local", "Ben", "Ben", "", ["ha_users"])
print("LLDAP bootstrap check complete.")
PY
