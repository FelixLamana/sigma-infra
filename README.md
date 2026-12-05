# SIGMA — Infraestructura de Servidor (`sigma-infra`)

**Sistema Inteligente de Gestión y Monitorización Ambiental**

[![License: Open Source](https://img.shields.io/badge/Filosofía-Open%20Source%20%26%20Maker-2ea44f)](#soberanía-del-dato-y-metodología)
[![ODS](https://img.shields.io/badge/Agenda%202030-ODS%203%20%7C%204%20%7C%2011%20%7C%2013%20%7C%2017-00689d)](#alineación-con-los-ods-agenda-2030)
[![Stack](https://img.shields.io/badge/Stack-Docker%20%7C%20MQTT%20%7C%20TimescaleDB%20%7C%20Grafana%20%7C%20Caddy-2496ed)](#arquitectura-del-sistema)

---

## Descripción del Proyecto

**SIGMA** es una plataforma *Open Source* de monitorización ambiental hiperlocal y en tiempo real orientada a entornos educativos. Su objetivo es proporcionar a centros escolares, administraciones públicas y asociaciones de familias datos fiables sobre calidad del aire, contaminación acústica e islas de calor para la concienciación ambiental y la toma de decisiones basadas en datos.

El proyecto integra a alumnado de **CFGB, CFGM y CFGS** de las familias profesionales de **Informática y Comunicaciones** y **Electricidad y Electrónica**, desplegando una red de **10 nodos sensores IoT** de hardware abierto alimentados de forma autónoma mediante paneles fotovoltaicos y baterías. Este repositorio contiene la **infraestructura de servidor local**, diseñada para ser 100% replicable por cualquier centro educativo bajo principios de **soberanía del dato**, dejando además la base lista para futuras capas de inteligencia artificial predictiva.

---

## Variables Ambientales Monitorizadas

Cada nodo sensor recopila y transmite de forma inalámbrica las siguientes métricas:

| Categoría | Parámetros |
| :--- | :--- |
| **Gases contaminantes** | Dióxido de Nitrógeno (NO₂), Monóxido de Carbono (CO) |
| **Compuestos volátiles** | Compuestos Orgánicos Volátiles (VOC), Compuestos de Azufre Volátiles (VSC) |
| **Partículas en suspensión** | PM 1.0, PM 2.5, PM 4 y PM 10 (polvo, polen y partículas de combustión) |
| **Confort y microclima** | Temperatura, Humedad relativa, Presión Atmosférica |
| **Contaminación acústica** | Nivel de Ruido ambiental |

---

## Arquitectura del Sistema

La infraestructura se despliega mediante contenedores Docker y se apoya en software libre para garantizar el control total de los datos dentro del propio centro educativo:

```text
[ Nodos IoT Autónomos (Solar + Batería) ]
                   │
                   ▼  MQTT sobre TLS (Auth + ACL por nodo)
          [ Eclipse Mosquitto ]
                   │
                   ▼  Suscripción interna
           [ Ingestor Python ]
                   │
                   ▼  Escritura de series temporales
        [ PostgreSQL + TimescaleDB ]
                   │
                   ▼  Consultas en tiempo real
               [ Grafana ] ◄──── [ Caddy (Reverse Proxy + HTTPS) ]
```

### Componentes principales

* **Eclipse Mosquitto (`mosquitto/`):** Broker MQTT securizado con TLS, autenticación individual por dispositivo y listas de control de acceso (`acl.conf`) para aislar los tópicos de cada nodo.
* **Ingestor (`ingestor/`):** Servicio en Python encargado de suscribirse a las lecturas del broker, validar las tramas recibidas y persistirlas de forma eficiente.
* **TimescaleDB (`db/`):** Base de datos orientada a series temporales sobre PostgreSQL para el almacenamiento histórico, agregación y analítica avanzada.
* **Grafana (`grafana/`):** Paneles de visualización en tiempo real y generación de indicadores para la comunidad educativa.
* **Caddy (`Caddyfile`):** Proxy inverso con gestión automática de certificados TLS/HTTPS.

---

## Estructura del Repositorio

```text
sigma-infra/
├── docker-compose.yml       # Orquestación de contenedores (Mosquitto, Ingestor, TimescaleDB, Grafana, Caddy)
├── Caddyfile                # Configuración del proxy inverso y HTTPS automático
├── setup.sh                 # Instalador interactivo/automatizado para el primer despliegue
├── db/                      # Scripts de inicialización de esquema e hipertablas en TimescaleDB
├── ingestor/                # Código fuente y Dockerfile del servicio ingestor MQTT -> BD
├── grafana/                 # Provisionamiento de datasources y dashboards
├── mosquitto/
│   └── config/
│       └── mosquitto.conf   # Configuración base del broker MQTT
└── scripts/
    ├── nuevo_nodo.sh        # Alta automatizada de credenciales y reglas ACL para nuevos nodos IoT
    └── sync_certs.sh        # Sincronización de certificados TLS para el broker MQTT
```

---

## Despliegue Rápido (Para Centros Educativos)

### Requisitos previos

* Servidor físico o máquina virtual Linux (ej. Proxmox VE con Ubuntu Server / Debian).
* **Docker** y **Docker Compose** instalados.
* Acceso a un nombre de dominio apuntando al servidor (si se habilita HTTPS público mediante Caddy).
* Permisos de superusuario (`sudo`).

### Instalación inicial

1. **Clona el repositorio:**
   ```bash
   git clone [https://github.com/TU_USUARIO/sigma-infra.git](https://github.com/TU_USUARIO/sigma-infra.git) /opt/sigma-infra
   cd /opt/sigma-infra
   ```

2. **Asegura permisos de ejecución (si no se conservaron al clonar):**
   ```bash
   chmod +x setup.sh scripts/nuevo_nodo.sh scripts/sync_certs.sh
   ```

3. **Ejecuta el asistente de instalación:**
   ```bash
   sudo ./setup.sh
   ```
   El script generará de forma local los secretos (`.env`), las credenciales de Mosquitto, las reglas ACL iniciales y levantará toda la pila de servicios.

### Gestión de nodos IoT

Para dar de alta un nuevo nodo sensor en el broker con sus propias credenciales y permisos aislados:

```bash
sudo ./scripts/nuevo_nodo.sh
```

Para sincronizar los certificados TLS renovados con el servicio de Mosquitto:

```bash
sudo ./scripts/sync_certs.sh
```

---

## Seguridad y Gestión de Secretos

Para garantizar que el repositorio pueda compartirse libremente entre centros sin exponer datos sensibles, todos los archivos generados en tiempo de despliegue están excluidos del control de versiones mediante `.gitignore`:

* `.env` — Variables de entorno y contraseñas de base de datos/servicios.
* `credenciales_nodos.txt` — Registro local de credenciales emitidas para los nodos IoT.
* `mosquitto/config/passwd` y `mosquitto/config/acl.conf` — Usuarios hash y reglas ACL locales del centro.
* `mosquitto/certs/` — Certificados y claves privadas TLS.

> **Importante:** Nunca elimines estas entradas del `.gitignore` ni subas credenciales reales a repositorios públicos.

---

## Alineación con los ODS (Agenda 2030)

El Proyecto SIGMA contribuye de forma directa a la divulgación y consecución de cinco Objetivos de Desarrollo Sostenible de la ONU:

* **ODS 3 — Salud y bienestar (Meta 3.9):** Reducción del impacto de la contaminación química y la polución en población escolar.
* **ODS 4 — Educación de calidad (Metas 4.4 y 4.7):** Desarrollo de competencias técnicas para el empleo y educación para el desarrollo sostenible.
* **ODS 11 — Ciudades y comunidades sostenibles (Meta 11.6):** Reducción del impacto ambiental urbano mediante datos hiperlocales.
* **ODS 13 — Acción por el clima (Meta 13.3):** Mejora de la educación y sensibilización medioambiental.
* **ODS 17 — Alianzas para lograr los objetivos (Meta 17.6):** Transferencia tecnológica y colaboración abierta entre centros educativos y empresas.

---

## Soberanía del Dato y Metodología

El desarrollo de SIGMA se sustenta en tres pilares de innovación:

* **Agile-Scrum en el aula:** Equipos multidisciplinares organizados en *Sprints* quincenales, con empresas colaboradoras del sector actuando como *Product Owner* y aportando mentoría técnica.
* **Soberanía Tecnológica y Cultura Maker:** Diseño integral del firmware y la arquitectura de datos con software libre, evitando dependencias de plataformas cerradas.
* **Aprendizaje-Servicio (ApS):** Aplicación práctica de los módulos profesionales de FP al servicio directo de la salud y la información de la comunidad educativa.

---

## Contribución y Licencia

Las contribuciones de otros centros educativos, docentes, alumnado y profesionales son bienvenidas mediante *Pull Requests* o *Issues*. Si replicas esta infraestructura en tu centro, comparte mejoras en dashboards, scripts de despliegue o documentación para ampliar la red abierta de SIGMA.
