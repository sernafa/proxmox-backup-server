# Proxmox Backup Server — Docker

[![Build image](https://github.com/sernafa/proxmox-backup-server/actions/workflows/build.yml/badge.svg)](https://github.com/sernafa/proxmox-backup-server/actions/workflows/build.yml)
[![Version check](https://github.com/sernafa/proxmox-backup-server/actions/workflows/version-check.yml/badge.svg)](https://github.com/sernafa/proxmox-backup-server/actions/workflows/version-check.yml)
[![GHCR](https://img.shields.io/badge/ghcr.io-proxmox--backup--server-2496ED)](https://github.com/sernafa/proxmox-backup-server/pkgs/container/proxmox-backup-server)

Run [Proxmox Backup Server](https://www.proxmox.com/en/products/proxmox-backup-server) (PBS) inside a Docker container, built from the **official Debian packages** published by Proxmox — no custom builds, no repackaging.

The image provides the full PBS experience: the web UI, the deduplicated chunk store, the PBS protocol for Proxmox VE guests, and the `proxmox-backup-client` tooling.

## Features

- Official PBS Debian packages from the `pbs-no-subscription` repository
- Web UI on port `8007` (HTTPS, self-signed certificate)
- Persistent configuration and datastores via bind mounts
- Automatic detection of new upstream releases → CI builds and pushes versioned images to GHCR
- Daily housekeeping (subscription status, MOTD) equivalent to the upstream timer
- Logs routed to `docker logs`

## Requirements

- Linux amd64 host (Docker, Podman or any OCI runtime)
- The container must run as **root** (PBS expects root privileges)
- `/run` mounted as tmpfs (recommended; checked at startup)

> Note: PBS inside Docker is a great fit for homelabs and remote targets, but it is **not** a substitute for a full PBS install: there is no kernel in the container, so host-level features (ZFS datasets, tape drives, bind mounts of block devices, ACME on port 80…) may need extra setup or are simply unavailable.

## Quick start (Docker Compose)

```bash
docker compose up -d
```

The bundled [`docker-compose.yml`](docker-compose.yml) pulls the published image from GHCR and uses **named volumes** for persistence, creating a starter datastore named `data` at `/var/lib/proxmox-backup/data`.

Then open `https://localhost:8007` and log in as `root@pam` with the password from `PASSWORD` (default in the image: `root`).

Pin a specific release by replacing `latest` with e.g. `4.2` or `4.2.16`, and update with `docker compose pull && docker compose up -d`. To run a locally built image instead, add `build: .` to the service (see [Building locally](#building-locally)).

## Docker CLI

```bash
docker run -d \
  --name pbs \
  --hostname pbs \
  -e PASSWORD=changeme \
  -e TZ=UTC \
  -p 8007:8007 \
  --tmpfs /run \
  --stop-timeout 120 \
  -v "$PWD/config:/etc/proxmox-backup" \
  -v "$PWD/data:/var/lib/proxmox-backup" \
  ghcr.io/sernafa/proxmox-backup-server:latest
```

## Configuration

### Environment variables

| Variable        | Default | Description                                                                                     |
| --------------- | ------- | ----------------------------------------------------------------------------------------------- |
| `PASSWORD`      | `root`  | Password for the `root@pam` web login. Applied on **first boot only**; persisted in the config volume afterwards. |
| `PASSWORD_HASH` | —       | Pre-hashed first-boot password (accepted by `chpasswd -e`), overrides `PASSWORD`.                 |
| `TZ`            | `UTC`   | Container timezone (affects schedules and displayed times).                                      |
| `DATASTORE`     | `data`  | Name of the datastore auto-created on first boot at `/var/lib/proxmox-backup/$DATASTORE`. Set to empty string to skip. |
| `DEBUG`         | `false` | `true` keeps the container alive even if the API daemon fails during early startup.              |

### Volumes

| Container path            | Purpose                                    |
| ------------------------- | ------------------------------------------ |
| `/etc/proxmox-backup`     | Configuration, keys, certificates          |
| `/var/lib/proxmox-backup` | Datastores, chunk stores, runtime history  |

### Ports

| Port  | Purpose                          |
| ----- | -------------------------------- |
| `8007`| Web UI + REST API (HTTPS)        |

### Changing the root password

The password is applied on the container's **first boot** and persisted (as a hash) in the configuration volume — restarts and image upgrades never revert it. Change it later from the CLI:

```bash
docker exec -it pbs pbs-password 'newpassword'   # non-interactive
docker exec -it pbs pbs-password                 # hidden input, prompted twice
```

Password changes made in the PBS web UI (User → Change Password) are persisted automatically too. If the configuration volume is wiped, the next boot is treated as a first boot and `PASSWORD`/`PASSWORD_HASH` applies again.

The image ships `bash` plus basic network troubleshooting tools (`ping`, `dig`, `nc`, `traceroute`, `ss`, `curl`, `nfs` client utilities), so most connectivity checks run directly inside the container:

```bash
docker exec -it pbs bash
docker exec pbs ping -c 3 192.168.1.50
```

## Image tags

Every release is published to `ghcr.io/sernafa/proxmox-backup-server` with three tags:

| Tag       | Meaning                        | Example   |
| --------- | ------------------------------ | --------- |
| `latest`  | Most recent upstream release   |           |
| `4.2`     | Latest patch of a minor line   | `4.2.9`   |
| `4.2.9`   | Exact upstream version         |           |

The exact package version (e.g. `4.2.9-1`) is recorded in the OCI label `org.opencontainers.image.version` and in `/etc/pbs-version` inside the image.

## How updates are automated

Two GitHub Actions workflows keep the image in sync with upstream:

1. **`version-check.yml`** (cron, weekly): fetches the upstream package index from `download.proxmox.com`, extracts the newest `proxmox-backup-server` version and compares it with the [`VERSION`](VERSION) file. If a newer version exists, it bumps the file, commits the change and invokes the build workflow.
2. **`build.yml`**: builds the image with Buildx and pushes it to GHCR tagged `latest`, `<major.minor>` and `<major.minor.patch>`. It can also be triggered manually from the Actions tab (optionally passing a specific version).

To change the cadence, edit the `cron` expression in `version-check.yml`.

## Using a remote NFS share as datastore

The image ships the NFS client tooling (`nfs-common`, `rpcbind`, `statd`). There are two ways to connect a remote NFS export:

### Option A — NFS volume managed by Docker (recommended)

Docker performs the mount on the host, so the container needs **no extra privileges**:

```yaml
services:
  pbs:
    # ... (as in docker-compose.yml)
    volumes:
      - ./config:/etc/proxmox-backup
      - nfsdata:/var/lib/proxmox-backup/nfs

volumes:
  nfsdata:
    driver: local
    driver_opts:
      type: nfs
      o: addr=192.168.1.50,rw,nfsvers=4
      device: ":/export/datastore"
```

Then add the datastore in the PBS UI (**Datastore → Add Datastore**) pointing at `/var/lib/proxmox-backup/nfs`.

### Option B — mount from inside the container

The container can mount NFS itself, but Docker blocks the `mount()` syscall by default. Add `SYS_ADMIN` and make sure the **host** has the `nfs` kernel module available:

```yaml
    cap_add:
      - SYS_ADMIN
```

```bash
docker exec -it pbs mount -t nfs4 192.168.1.50:/export/datastore /var/lib/proxmox-backup/nfs
```

`rpcbind` and `statd` are started by the entrypoint automatically (needed for NFSv3 and file locking). Note that mounts made this way do not survive container recreation; Option A is the durable approach.

## First steps after boot

1. Open `https://<host>:8007` and log in as `root@pam`.
2. Change the root password (**User Management → Change Password**) or set a strong `PASSWORD`/`PASSWORD_HASH` env var.
3. Create or review your datastore (**Datastore → Add Datastore**). The auto-created `data` datastore lives under `/var/lib/proxmox-backup/data`.
4. From a Proxmox VE node, add the storage: **Datacenter → Storage → Add → Proxmox Backup Server**, using the container's hostname/IP, port `8007`, fingerprint of the certificate (shown in PBS **Administration → Certificate**), and an API token or root credentials.
5. For email notifications, configure an SMTP target under **Configuration → Notification Targets** (the container does not run a local MTA).

## Building locally

```bash
docker build --build-arg VERSION="$(cat VERSION)" -t proxmox-backup-server:local .
```

To run the local build through Compose, point the service's `image:` at `proxmox-backup-server:local` and add `build: .`.

## Troubleshooting

- **`/run is not a tmpfs` warning** — add `--tmpfs /run` (or `tmpfs: [/run]` in `docker-compose.yml`) so runtime state does not survive restarts.
- **`wrong user (0 != 34)` on the config directory** — PBS requires `/etc/proxmox-backup` to be owned by the `backup` user. Docker Desktop bind mounts (macOS/Windows) accept `chown` but silently ignore it; use the named volumes from `docker-compose.yml`. On Linux hosts, bind mounts work — the entrypoint `chown`s them on start.
- **Backups fail with `EINVAL: Invalid argument`** — only relevant on ARM hosts with 16k page kernels; this image targets amd64.
- **Forgot the root password** — change it with `docker exec -it pbs pbs-password 'newpassword'`. If the configuration volume was wiped, `PASSWORD` applies again on the next (first) boot.
- **Web UI unreachable** — check `docker logs pbs`; the healthcheck probes `https://localhost:8007` inside the container.

## Credits & disclaimer

This project is an independent community effort; it is not affiliated with, sponsored by, or endorsed by Proxmox Server Solutions GmbH. "Proxmox" and "Proxmox Backup Server" are trademarks of their respective owners.

Thanks to the homelab containerization community (notably the dockur and qemus projects) for exploring this space before us.

## License

[MIT](LICENSE)
