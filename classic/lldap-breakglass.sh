#!/bin/bash
# Break-glass access to LLDAP Web UI without Traefik or Authelia:
#   From MacBook:
#     ssh -t -L 17170:127.0.0.1:17170 jiri@lisa.sellerdale.com "~/docker-swarm-configs/classic/lldap-breakglass.sh"
#   Then open http://127.0.0.1:17170 in your browser and log in as "admin" with the printed password.
set -euo pipefail
CID="$(docker ps -q -f name=lldap_lldap | head -n1)"
[ -n "$CID" ] || { echo "lldap container is not running" >&2; exit 1; }
PID="$(docker inspect -f "{{.State.Pid}}" "$CID")"
echo "=== LLDAP Break-Glass ==="
echo "Local URL     : http://127.0.0.1:17170"
echo "Admin username: admin"
echo -n "Admin password: "
sudo cat /mnt/docker/lldap/.breakglass/lldap_admin_password
echo
echo "Forwarding 127.0.0.1:17170 -> LLDAP container 127.0.0.1:17170 (Ctrl-C to stop)..."
exec sudo python3 - "${PID}" << "PY"
import os, socket, threading, sys
pid = sys.argv[1]
with open("/proc/self/ns/net") as host_ns, open(f"/proc/{pid}/ns/net") as cont_ns:
    host_fd = os.dup(host_ns.fileno())
    cont_fd = os.dup(cont_ns.fileno())

srv = socket.socket()
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", 17170))
srv.listen(32)

lock = threading.Lock()
def open_upstream():
    with lock:
        os.setns(cont_fd, os.CLONE_NEWNET)
        try:
            u = socket.create_connection(("127.0.0.1", 17170), timeout=5)
            u.settimeout(None)
            return u
        finally:
            os.setns(host_fd, os.CLONE_NEWNET)

def pump(a, b):
    try:
        while True:
            d = a.recv(65536)
            if not d: break
            b.sendall(d)
    except Exception:
        pass
    finally:
        for s in (a, b):
            try: s.close()
            except Exception: pass

while True:
    c, _ = srv.accept()
    try:
        u = open_upstream()
    except Exception:
        c.close()
        continue
    threading.Thread(target=pump, args=(c, u), daemon=True).start()
    threading.Thread(target=pump, args=(u, c), daemon=True).start()
PY
