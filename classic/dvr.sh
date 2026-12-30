#!/bin/bash
# Private image on ghcr.io: jiri's docker login comes from Ansible (role docker).
docker stack deploy dvr -c dvr.yml --prune --with-registry-auth
