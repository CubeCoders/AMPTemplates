# Dune Awakening: AMP scripts

These scripts run a self-hosted Dune Awakening battlegroup (Postgres,
RabbitMQ, director, gateway and the UE5 map servers) in one AMP instance.
PreStartStages start the background services; `console.sh` is the
foreground process.

## Layout

Paths are relative to `{{$FullRootDir}}`.

```
scripts/         downloaded by the update stages
depot/           link to the SteamCMD install (app 4754530, PTC 3104830)
extracted/       OCI rootfs trees, written by install.sh
  ├── postgres/  Postgres 17.4 (Alpine musl)
  ├── mq/        RabbitMQ 3.13 + Erlang OTP 26 + OpenSSL
  ├── director/  Battlegroup Director (.NET AOT)
  ├── text-router/ Text Router (.NET AOT)
  ├── gateway/   Gateway Service (Python 3.12)
  ├── db-utils/  ToolsDB / resetdb (Python 3.12)
  └── game-server/ UE5 dedicated server
server/state/    persistent across restarts and updates
  ├── pg/data/   Postgres PGDATA
  ├── ue5-saved/ UE5 Saved directory
  ├── world-name FLS-registered WorldName
  ├── rmq-secret RMQ HTTP auth secret
  ├── rmq-certs/ self-signed TLS cert (CN = $DUNE_EXTERNAL_IP)
  ├── ports.env  internal service ports
  ├── schema-loaded marker: schema loaded by resetdb
  └── director_config.ini, ondemand.ini, UserOverrides.ini (admin-editable)
runtime/         regenerated every start
  ├── amp.env    AMP settings passed to prestart.sh
  ├── mq-admin/  rendered rabbitmq.conf
  ├── mq-game/   rendered rabbitmq.conf
  ├── postgres.conf, director-conf.d/
  ├── postgresql/ PG unix socket dir
  ├── pids/      PID files for every service
  └── ue5-<map>.env per-map server env
logs/            per-service log files (console.sh tails these)
```

## Phases

### Update phase (`UpdateStages`)

1. One `FetchURL` stage per file into `scripts/`. Each `scripts/<path>` lives
   in AMPTemplates as `duneawakening-<path with / as ->` (this README is not
   downloaded). A new script needs its own stage in `duneawakeningupdates.json`.
2. SteamCMD download of the production or PTC app, picked by `ReleaseVersion`.
3. Link `depot/`, then `scripts/install.sh {{$FullRootDir}}`: extracts the
   OCI tars and patchelfs the musl-linked binaries.

### Start phase (`PreStartStages`)

1. `scripts/prestart.sh BASE`: JWT decode and WorldName, RMQ secret, TLS cert,
   `initdb` and schema load via `resetdb.py` on first run, update_maps.sh maps
   into `world-template.yaml`, runtime configs, UE5 Saved dir, director and
   admin config files.
2. `scripts/start-pg.sh BASE`: Postgres
3. `scripts/migrate-db.sh BASE`: schema migrations
4. `scripts/start-mq-admin.sh BASE`: admin broker
5. `scripts/start-mq-game.sh BASE`: TLS game broker
6. `scripts/start-text-router.sh BASE`
7. `scripts/start-mock-k8s.sh BASE`: mock Kubernetes API that turns director
   scale requests into `start-ue5.sh` launches
8. `scripts/start-director.sh BASE`
9. `scripts/start-gateway.sh BASE`: waits for "Monitoring for servers"

Each start script launches its service in the background and waits until it
is ready. UE5 map servers are started by mock-k8s, not by a stage.

### Director config

The director reads `director_config.ini` from its own workdir
(`extracted/director/.../BattlegroupDirector/`), nothing else. prestart.sh
keeps Funcom's shipped copy as `director_config.ini.funcom`, merges it into
the admin copy `state/director_config.ini`, then writes admin copy +
`templates/director.ini` overlay (Funcom's `update_maps.sh` keys; overlay
wins) + missing-map fixes back to the workdir file. Per-map keys
(`MinServers`, ...) hot-reload; `InstancingModes` only at director start.

mock-k8s ignores director scale requests only for maps in
`AlwaysWarmMaps` and starts/stops every other map on demand. prestart.sh
forces Survival_1 and Overmap into it: the director answers travel to a
`SingleServer`/`Dimension` map with P83 (code 17) when no server runs and
never asks for one. `ClassicalInstancing` maps in `AlwaysWarmMaps` (Deep
Desert, hubs) are kept warm by the director instead: prestart.sh sets their
`MinServers=1` and writes `$BASE/ondemand.ini` (read before the state copy)
without them. Left to mock-k8s, the director powered them down when idle,
dropped them from its pool, and travel to them queued forever.

### Foreground process (`App.ExecutableLinux`)

`scripts/console.sh BASE`: verifies PID files, prints a ready marker,
multiplexes service logs, and on SIGTERM stops services in reverse order.

## Env contract

AMP does not pass `App.EnvironmentVariables` to PreStartStages, so the
prestart stage passes these on its command line and prestart.sh saves them
to `runtime/amp.env` for the later stages.

| Var | Source | Required |
|---|---|---|
| `DUNE_JWT` | `{{FlsServiceAuthToken}}` | yes |
| `DUNE_WORLD_TITLE` | `{{WorldTitle}}` | yes |
| `DUNE_REGION` | `{{Region}}` | yes |
| `DUNE_BIND_IP` | `{{$ApplicationIPBinding}}` | yes |
| `DUNE_EXTERNAL_IP` | `{{PublicIPMode}}` | yes |
| `DUNE_WORLD_NAME_OVERRIDE` | `{{WorldNameOverride}}` | optional |
| `DUNE_HOST_DC_ID` | `{{ProviderName}}` | optional |
| `DUNE_MQ_GAME_PORT`, `DUNE_MQ_GAME_MGMT_PORT` | `{{$RmqGamePort}}`, `{{$RmqGameHttpPort}}` | yes |
| `K8S_POOL_GAME_PORT_BASE` | `{{$GamePort}}` | yes |
| `DUNE_MQ_START_TIMEOUT` | `{{MqStartTimeout}}` | optional |

`DUNE_RELEASE_VERSION` (`{{ReleaseVersion}}`) selects the Steam app and the
FLS environment. Other internal ports are picked per instance by
`allocate_internal_ports` in lib.sh. Ports and settings are defined in the
`duneawakening*.json` and `duneawakening.kvp` template files.
