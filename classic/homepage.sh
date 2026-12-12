#!/bin/bash
# Private image on ghcr.io: jiri's docker login comes from Ansible (role docker).
docker stack deploy homepage -c homepage.yml --prune --with-registry-auth
