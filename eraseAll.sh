#!/usr/bin/env bash
sudo docker compose down -v --remove-orphans
docker system prune -a --volumes -f
