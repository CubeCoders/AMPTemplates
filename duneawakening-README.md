# Dune Awakening — AMP scripts

These scripts implement the Dune Awakening dedicated server for AMP.  They
replace the k3s + systemd setups we used during reverse-engineering with
an AMP-native pattern (PreStartStages + foreground console).

## Layout

Everything below is relative to `{{$FullBaseDir}}`.

```
scripts/         this directory — pulled by AMP's first update stage
depot/           SteamCMD download (Funcom IGW depot, app 3014830)
extracted/       OCI rootfs trees, written by install.sh
  ├── postgres/  Postgres 17.4 (Alpine musl)
  ├── mq/        RabbitMQ 3.13 + Erlang OTP 26 + OpenSSL
  ├── director/  Battlegroup Director (.NET AOT)
  ├── text-router/ Text Router (.NET AOT)
  ├── gateway/   Gateway Service (Python 3.12)
  ├── db-utils/  ToolsDB / resetdb (Python 3.12)
  └── game-server/ UE5 dedicated server
state/           persistent across restarts AND updates
  ├── pg/data/   Postgres PGDATA
  ├── ue5-saved/ UE5 Saved directory
  ├── world-name FLS-registered WorldName
  ├── rmq-secret RMQ HTTP-token auth secret
  ├── rmq-certs/ Self-signed TLS cert (CN = $DUNE_EXTERNAL_IP)
  └── schema-loaded marker — schema has been ToolsDB-loaded
runtime/         regenerated every container start
  ├── mq-admin/  rendered rabbitmq.conf
  ├── mq-game/   rendered rabbitmq.conf
  ├── postgres.conf, director-conf.d/
  ├── postgresql/ PG unix socket dir
  ├── pids/      PID files for every service
  └── ue5-{Survival_1,Overmap}.env
logs/            per-service log files (console.sh tails these)
```

## Phases

### Update phase (`UpdateStages` in AMP template)

1. `FetchURL` → `scripts/`, one stage per file. Each `scripts/<path>` lives in
   AMPTemplates as `duneawakening-<path with / as ->` (this README isn't
   downloaded). A new script needs its own stage in `duneawakeningupdates.json`.
2. `SteamCMD 3014830` → `depot/`
3. `Executable scripts/install.sh {{$FullBaseDir}}` — extract OCI tars, patchelf
   the musl-linked binaries.

### Start phase (`PreStartStages`)

1. `scripts/prestart.sh BASE` — JWT decode → WorldName, RMQ secret, TLS cert,
   `initdb` if first run, schema load via `resetdb.py`, seed `world_partition`,
   render runtime configs, symlink UE5 Saved dir.
2. `scripts/start-pg.sh BASE` — bg postgres + wait
3. `scripts/start-mq-admin.sh BASE` — bg admin broker + wait
4. `scripts/start-mq-game.sh BASE` — bg TLS broker + wait
5. `scripts/start-text-router.sh BASE` — bg + wait
6. `scripts/start-director.sh BASE` — bg + wait
7. `scripts/start-gateway.sh BASE` — bg + wait for "Monitoring for servers"
8. `scripts/start-ue5.sh BASE Survival_1` — bg + wait for `farm_state.ready=true`
9. `scripts/start-ue5.sh BASE Overmap` — bg + wait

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
never asks for one.

### Foreground process (`App.ExecutableLinux`)

`scripts/console.sh BASE` — verifies PID files, prints a ready marker,
multiplexes service logs, and on SIGTERM stops services in reverse order.

## Env contract (set by AMP via `App.EnvironmentVariables`)

| Var | Source | Required |
|---|---|---|
| `DUNE_JWT` | `{{FlsServiceAuthToken}}` | yes |
| `DUNE_WORLD_TITLE` | `{{WorldTitle}}` | yes |
| `DUNE_REGION` | `{{Region}}` | yes |
| `DUNE_BIND_IP` | `{{$ApplicationIPBinding}}` | yes |
| `DUNE_EXTERNAL_IP` | `{{$ExternalIP}}` or `{{ManualPublicIP}}` | yes |
| `DUNE_WORLD_NAME_OVERRIDE` | `{{WorldName}}` | optional |
| `DUNE_PG_PORT`, `DUNE_MQ_*_PORT`, etc. | port-ref expansions | yes |

The full port list and AMP template JSON live in `../template/`.
