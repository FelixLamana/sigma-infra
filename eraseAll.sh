#!/usr/bin/env bash
sudo docker compose down -v --remove-orphans
docker system prune -a --volumes -f
# Secretos, copias de respaldo y volcados
sudo rm -f .env credenciales_nodos.txt docker-compose.yml.bak backup_sigma_*.dump *.csv

# Credenciales y ACLs autogeneradas por setup.sh
sudo rm -f mosquitto/config/passwd mosquitto/config/acl.conf

# Certificados PKI locales y persistencia/logs de Mosquitto
sudo rm -rf mosquitto/certs/* mosquitto/certs/.san_list
sudo rm -rf mosquitto/data/* mosquitto/log/*

# Si tienes certificados locales montados para Caddy
sudo rm -rf caddy/certs/* caddy/data/*

# Eliminar tarea cron si quieres dejar el sistema completamente de fábrica (setup.sh la recrea)
sudo rm -f /etc/cron.d/sigma-sync-certs

# Devolver la propiedad del directorio al usuario sigma para operar con Git sin sudo
sudo chown -R sigma:sigma /opt/sigma-infra
