# Horus DevTool

CLI toolkit para el flujo de desarrollo diario en Horus: sesiones AWS, túneles SSM,
conexión a bases de datos Aurora, Kafka local y más.

## Instalación (bootstrap)

Deja listo el toolchain completo y el comando `horus` (idempotente). Requiere **Git** y, en Windows, **Git Bash** (o MSYS2/UCRT64). Hay dos modos:

```bash
bash <(curl -fsSL --ssl-no-revoke https://raw.githubusercontent.com/x-aolivares/horus-devtool/master/install.sh)
```

- **Modo empaquetado (uso diario):** el one-liner de arriba no clona nada — pip instala el comando `horus` desde GitHub `@master` en el Python de Odín, y la web Angular viaja dentro del paquete (`horus_api/static`). Para actualizar: `horus update`.
- **Modo desarrollo:** si lo ejecutás dentro de un repo ya clonado (`bash install.sh`), instala en modo editable desde ese clon (front con `npm install` como hasta ahora).
- `curl ... | bash` también funciona, pero no puede recargar la shell actual automáticamente (luego hacé `source ~/.bashrc`).

## Desinstalación

```bash
bash <(curl -fsSL --ssl-no-revoke https://raw.githubusercontent.com/x-aolivares/horus-devtool/master/uninstall.sh)
```

- Si lo ejecutás desde fuera del repo, desinstala todo y elimina el repo clonado en esa ruta si existe (en modo empaquetado no hay clon: solo se desinstala el comando).
- Si lo ejecutás dentro del repo (`bash uninstall.sh`), desinstala todo lo gestionado pero **no elimina el código fuente** (para poder reinstalar sin volver a GitHub).
- Orden de baja recomendado: **Ares/Horus primero, Odín al final** (Horus/Ares liberan su consumidor en Odín; el GC borra cada dependencia cuando queda sin consumidores).

## Qué instala el bootstrap

`install.sh` garantiza el toolchain vía **Odin** (versiones definidas en `backend/config/env.base`: `PYTHON_VERSION`, `NODE_VERSION`, `NPM_VERSION`, `ANGULAR_CLI_VERSION`; Maven lo versiona Odin en su `toolchain.env`) y deja `horus` y las herramientas listos en el PATH. Odín es la única verdad de dependencias: persiste el PATH de sus runtimes en Git Bash **y** en el PATH de Usuario de Windows (PowerShell/apps); Horus no persiste PATH de Odín por su cuenta. Todo se instala a nivel usuario (sin admin): lo compartido vía Odin en `~/.odin/tools` y lo propio de Horus en `~/.horus/tools`:

1. **Python** — versión requerida, instalado por Odin en `~/.odin/tools/python`.
2. **Node + npm** — versión requerida, instalado por Odin en `~/.odin/tools/node`.
3. **Angular CLI** — versión alineada al proyecto, vía Odin (`angular`).
4. **Maven** — instalado por Odin (capacidad `maven`) en `~/.odin/tools/maven`, con `mvn` en el PATH y `MAVEN_HOME` exportado (Git Bash + variable de Usuario de Windows); la versión objetivo es la del `toolchain.env` de Odin.
5. **AWS CLI** — `awscli` (Python, vía Odin) si falta.
6. **Session Manager Plugin** — instalado por Odin en `~/.odin/tools/session-manager-plugin` si falta.
7. **Backend** — el comando `horus`: editable desde el clon (`pip install -e .`) o empaquetado desde GitHub (one-liner). El front Angular compilado viaja dentro del paquete (`backend/api/horus_api/static/`): para actualizarlo, `cd frontend && npm run build` y copiar `dist/browser/` ahí en el mismo commit.
8. **Kafka** — server + Kafdrop UI en `~/.odin/tools/kafka` (instalado por Odin); las configs del proyecto quedan en `devkit/kafka/config`.
9. **Config** — solo la integración de shell (`horus setup`); los archivos `env.*` no se solicitan ni se crean automáticamente.

> **Nota:** Kafka (server y Kafdrop UI) requiere **Java 25+**. `install.sh` (vía Odin) lo instala automáticamente (Temurin) en `~/.odin/tools/java` si no hay `java` en el PATH.

### Estructura de Kafka

Herramientas (instalación, estandarizada):

```
~/.odin/tools/kafka/
├── kafka-core/        # bin/, config/, libs/
└── kafka-ui/          # main.jar (Kafdrop)
```

Configuración (en el repo, source of truth):

```
devkit/kafka/config/
├── server/server.properties
└── ui/config.yml
```

Para subir versiones del toolchain, editá `PYTHON_VERSION`/`NODE_VERSION`/`NPM_VERSION`/`ANGULAR_CLI_VERSION` en `backend/config/env.base` y volvé a ejecutar `install.sh`.

## Configuración

Ni el bootstrap ni `horus setup` solicitan ni crean archivos `.env`: los creás cuando los necesites. La configuración de entornos se maneja con archivos en `backend/config/`:

- `env.base` — valores compartidos (base). Se crea desde `env.base.example`.
- `env.<ambiente>` — por entorno (`env.qa`, `env.dev`, etc.). Crear manualmente desde `backend/config/env.environment.example` o con:

```bash
horus make environment qa
```

Comandos útiles:

```bash
horus setup               # solo integración de shell (no crea ni valida env.*; sin instalaciones)
horus config              # mostrar config actual
horus config dev          # mostrar config de un ambiente
odin open horus           # ir al repo de Horus (vía Odín)
```

> Próximamente la configuración también se podrá editar desde la web (sin tocar archivos a mano).

## Actualizar

Después de cada cambio/commit:

```bash
horus update              # empaquetado: pip desde GitHub @master · editable: git pull + pip install -e .
```

## Comandos

### AWS

```bash
horus aws session        # Iniciar sesion SSO (aws sso login)
horus aws mfa             # Generar token MFA + configurar perfil
```

### Base de datos

```bash
horus db up dev           # Tunnel + token (bloquea)
horus db up dev -d        # Tunnel + token (background)
horus db up qa -r         # Tunnel + auto-refresh cada 12 min
horus db up qa -r -d      # Tunnel + auto-refresh en background
horus db refresh dev      # Solo regenerar token y guardar en .env.local
```

### SSM Tunnels (port-forwarding)

```bash
horus ssm connect 8080 qa cap              # Tunnel a cluster (bloquea)
horus ssm connect 8080 qa cap -d           # Tunnel a cluster (background)
horus ssm connect 8080,9090,3000 qa cap    # Multiples puertos (bloquea)
horus ssm connect "8080 9090 3000" qa cap  # Multiples puertos (bloquea)
horus ssm producer qa                # Tunnel a producer (bloquea)
horus ssm producer qa -d             # Tunnel a producer (background)
horus ssm kafdrop qa                 # Tunnel a Kafdrop UI
horus ssm databricks dev             # Tunnel a Databricks
horus ssm kill                       # Matar todos los túneles SSM activos
```

### Kafka local

```bash
horus kafka up server                # Iniciar Kafka (KRaft)
horus kafka up server -d             # Iniciar Kafka en background
horus kafka up ui                    # Iniciar Kafdrop UI
horus kafka up ui -d                 # Kafdrop UI en background
horus kafka up clean                 # Resetear storage de Kafka
horus kafka down                     # Detener Kafka
```

### Workflows compuestos

```bash
horus workflow debug-local qa        # Sesion AWS + tunnel DB + Kafka + agents
```

### Utilidades

```bash
horus version                        # Version instalada
horus config                         # Mostrar config actual
horus config dev                     # Mostrar config de un ambiente
odin open horus                        # Ir al directorio del proyecto (vía Odín)
horus setup                          # Solo shell integration (no crea ni valida env.*)
horus reload                         # Reinstalar paquete + recargar .bashrc
horus py-purge                       # Limpiar cache pip
```

## Flujo típico: debug local

```bash
# 1. Iniciar sesion AWS
horus aws session

# 2. Tunnel a base de datos + auto-refresh
horus db up qa -d

# 3. (Opcional) Tunnel a cluster para probar endpoints
horus ssm connect 8080 qa cap -d

# 4. Iniciar Kafka
horus kafka up server -d

# 5. Iniciar Kafdrop
horus kafka up ui -d

# 6. Levantar el Kafka Agent (puerto 9091)
# Desde la web: Workflow → Kafka local → panel «Kafka Agent» → Levantar.
# Desde la terminal:
python -m horus_api.kafka_agent_server

# 7. Al terminar, limpiar
horus ssm kill
horus kafka down
```

## Detener procesos en background

| Que inicio | Como detener |
|---|---|
| `horus db up ... -d` | `horus ssm kill` |
| `horus ssm connect ... -d` | `horus ssm kill` |
| `horus kafka up server -d` | `horus kafka down` |
| `horus kafka up ui -d` | `horus kafka down` |
| `python -m horus_api.kafka_agent_server` | «Parar» en el panel «Kafka Agent» de la web |

## Nueva sintaxis (Docker-like)

La CLI soporta una sintaxis nueva inspirada en Docker, con retrocompatibilidad total:
los comandos viejos (`horus db up`, `horus ssm ...`, `horus kafka up ...`) siguen funcionando.

```bash
horus run db dev              # Tunnel + token (bloquea)
horus run db dev -d           # Tunnel + token (background)
horus run db qa -r            # Tunnel + auto-refresh cada 12 min
horus run db qa -r -d         # Tunnel + auto-refresh en background

horus run tunnel 8080 qa cap  # Tunnel a cluster
horus run tunnel producer qa  # Tunnel a producer
horus run tunnel kafdrop qa   # Tunnel a Kafdrop UI
horus run tunnel databricks dev  # Tunnel a Databricks

horus run kafka server -d     # Kafka en background
horus run kafka ui -d         # Kafdrop UI en background
horus run kafka clean         # Resetear storage de Kafka
horus run workflow dev        # Ejecutar el workflow executor

horus stop kafka              # Detener Kafka server
horus stop kafka ui           # Detener Kafdrop UI
horus stop tunnel             # Matar túneles SSM activos

horus login aws               # Iniciar sesion SSO
horus login mfa <user> <token>  # Generar credenciales MFA

horus exec aws dev s3 ls      # Ejecutar aws con el profile/region del entorno

horus logs db dev             # Logs del tunnel de DB
horus logs kafka server -f    # Seguir logs de Kafka server
horus logs tunnel -n 100      # Ultimas 100 lineas de los túneles
```

## Web de Region Sync

```bash
horus web --build                    # Compilar el frontend Angular + abrir la web
horus web --no-browser               # Servir sin abrir el navegador
horus web --port 9000                # Servir en otro puerto
```

Por defecto sirve en `http://127.0.0.1:8765`. No es 8000 a propósito: ese puerto
es el default de vLLM, y el plugin de auto-descubrimiento de OpenCode sondea
`http://127.0.0.1:8000/health` y `/v1/models` cada 30 segundos. Con la web en el
8000, esos GET caían en el catch-all de la SPA, respondían 200 con el
`index.html` y ensuciaban el access log con dos líneas cada medio minuto.

La web (diff de DB, compilación entre ambientes, consultas SQL y migraciones de
datos, diff de parámetros/secretos) se sirve desde `frontend/` (Angular). El
frontend **no se commitea compilado**: si no existe `frontend/dist/browser`,
`horus web` avisa que falta el build. Para compilar el frontend hace falta
**Node.js >= 24.15**:

```bash
cd frontend && npm install && npm run build
```

### Modo desarrollo: recargar sin reiniciar la API

`horus web` sirve los archivos de `frontend/dist/browser` leyendo del disco en
cada request, así que **no hace falta reiniciar la API cuando cambia el
frontend**: alcanza con recompilar y recargar el navegador.

```bash
# Terminal 1 — recompila solo, ~0.5s por cambio
cd frontend && npm run watch

# Terminal 2 — sirve la API (--no-build evita recompilar, ya lo hace el watch)
horus web --no-build
```

`npm run watch` escribe en el mismo `dist/browser` que sirve la API, en
configuración `development` (sin hash de nombre ni minificación). Guardas el
archivo, esperás el "Bundle generation complete" y recargás el navegador.

Sólo hay que reiniciar `horus web` cuando cambia el **backend** (Python).

### Stack

- **Backend**: Python 3.14, FastAPI, uvicorn
- **Frontend**: Angular 22, Material 3, Tailwind CSS 4
- **Infra local**: scripts `horus` (Python/Typer)

Estructura del proyecto:

```
horus-devtool/
├── backend/
│   ├── api/             # Horus API (Python/FastAPI)
│   ├── cli/             # Horus CLI (Typer)
│   ├── config/          # Plantillas y configuración del entorno
│   ├── data/            # Datos estáticos
│   ├── library/         # Horus Library (Python)
│   └── tests/           # Suite de tests
├── frontend/            # App Angular (source)
│   └── src/
├── docs/                # Documentación + requirements
├── devkit/              # Configs de Kafka (devkit/kafka/config)
└── pyproject.toml
```

> La capa legacy de Bash (`scripts/`, `lib/`, `commands/`) fue retirada. La
> herramienta vive en el paquete Python.

### Para contribuidores (API / Frontend)

```bash
# API en modo desarrollo (con reload)
uvicorn horus_api.app:app --reload --port 8765

# Frontend en modo desarrollo (proxy a la API)
cd frontend && npm start
```
