# Forgejo Quadlet

Run rootless containerized [Forgejo](https://forgejo.org/) with PostgreSQL as
systemd services with Podman 5.

## Setup

Clone this repo and enter the directory.
Next, create an `inventory.yml` with the following variables:

```yaml
all:
  hosts:
    #127.0.0.1:
    #  ansible_connection: local
    #  ansible_user: myuser
    192.168.100.42:
      ansible_connection: ssh
      ansible_user: myuser
      ansible_ssh_private_key_file: ~/.ssh/my.key
  vars:
    forgejo_domain: "git.example.com"
    #forgejo_https_port: 3000
    #forgejo_ssh_port: 2222
    #forgejo_root_url: "https://git.example.com:3000/"
    #forgejo_storage_dir: "/var/mnt/storage/forgejo"
    ansible_become_password: "MYSUDOPW"
```

| Variable | Default | Meaning |
| --- | --- | --- |
| `forgejo_domain` | (required) | Host name in clone URLs and links |
| `forgejo_https_port` | `3000` | Host port for HTTPS (Envoy) |
| `forgejo_ssh_port` | `2222` | Host port for git over SSH (Forgejo's built-in server) |
| `forgejo_root_url` | `https://<forgejo_domain>:<forgejo_https_port>/` | Public URL |
| `forgejo_storage_dir` | `~/storage/forgejo` | Absolute path for all data and configuration |

The playbook creates `forgejo_storage_dir`; the user must be able to write
there. The files under `.config/` are templates that the playbook renders with
these settings.

Note: The Ansible Playbook expects the TLS certs for use with Forgejo's Envoy proxy to already
be present at `<forgejo_storage_dir>/certs/certificate.{key,pem}` on the target machine.

Envoy reloads the certificate when a file is moved into `certs/`, not when
the files are written over in place. To replace them, write the new files
next to the old ones and move them into place, the certificate first; keep
the key readable only by the user:

```bash
install -m 0644 new.pem <forgejo_storage_dir>/certs/.certificate.pem
mv -f <forgejo_storage_dir>/certs/.certificate.pem <forgejo_storage_dir>/certs/certificate.pem
install -m 0600 new.key <forgejo_storage_dir>/certs/.certificate.key
mv -f <forgejo_storage_dir>/certs/.certificate.key <forgejo_storage_dir>/certs/certificate.key
```

In between, Envoy logs one "Failed to reload certificates" warning: the new
certificate doesn't match the old key yet. It loads both once the key is in
place.

Run the playbook with `ansible-playbook playbook.yml`.

Go to `https://git.example.com:3000`. On the first visit Forgejo shows its
installer with the database and server settings filled in; create the admin
account there.

## What runs

Two pods on the `forgejo` podman network:

- `forgejo`: the Forgejo server and Envoy. Envoy terminates TLS on
  `forgejo_https_port`. Forgejo's own SSH server is published on
  `forgejo_ssh_port`.
- `forgejo-database`: PostgreSQL. It publishes no port on the host; Forgejo
  reaches it as `forgejo-db:5432`. The password is the podman secret
  `forgejo-db-password`, which the playbook generates once. If you create it
  by hand, leave out the trailing newline
  (`printf '%s' "$password" | podman secret create forgejo-db-password -`):
  PostgreSQL keeps it as part of the password, Forgejo strips it.

Under `forgejo_storage_dir`:

| Path | Content |
| --- | --- |
| `data/` | Forgejo's `/var/lib/gitea`: repositories, LFS objects, attachments, and `custom/conf/app.ini` |
| `db/` | PostgreSQL's data directory |
| `backup/` | Database dumps, see below |
| `certs/`, `envoy/` | TLS certificate and Envoy config |
| `forgejo.env` | Settings passed to Forgejo, rendered from `templates/forgejo.env.j2` |

## Updates

`podman-auto-update.timer` pulls new images for every container with
`AutoUpdate=registry`. Image tags follow a major version (`17-rootless`,
`16`, `v1.40-latest`), so updates within it arrive automatically.
[Renovate](https://docs.renovatebot.com/) opens pull requests for new major
versions. PostgreSQL majors wait on the Dependency Dashboard, since they need
a dump and restore.

A drop-in makes `podman-auto-update.service` require `forgejo-backup.service`:
if the database backup fails, no image is updated. This applies to every
container of the user that has `AutoUpdate=registry`.

## Backups

`forgejo-backup.service` (`bin/backup.sh`) dumps the database with `pg_dump`
and copies `app.ini`, which holds the secrets Forgejo generated at install
time, to `<forgejo_storage_dir>/backup/<timestamp>/`. It keeps the newest 10
(`KEEP`). It runs nightly at 04:15 (`forgejo-backup.timer`) and before every
automatic update.

Back up `forgejo_storage_dir` off the host, `data/` and `backup/` included.
Back up the podman secrets too (`~/.local/share/containers/storage/secrets`):
they hold the database password.

To restore a backup, restore the dump into an empty database. A newer Forgejo,
for example after an automatic update, has tables and foreign keys the older
dump doesn't know, and `pg_restore --clean` can't drop them: the restore fails,
and the database is not restored.

```bash
systemctl --user stop forgejo-pod.service
podman exec forgejo-db dropdb --username=forgejo --force forgejo
podman exec forgejo-db createdb --username=forgejo forgejo
podman exec -i forgejo-db pg_restore --username=forgejo --dbname=forgejo \
  --no-owner < <forgejo_storage_dir>/backup/<timestamp>/forgejo-db.dump
cp <forgejo_storage_dir>/backup/<timestamp>/app.ini <forgejo_storage_dir>/data/custom/conf/app.ini
systemctl --user start forgejo-pod.service
```

Started like this, a newer Forgejo migrates the restored database forward
again. To go back to the Forgejo version the backup came from instead, do this
before the last command. A newer version may have converted the search indexes
to a format the older one can't read; Forgejo rebuilds them on start.

```bash
rm -rf <forgejo_storage_dir>/data/indexers
# set Image= in ~/.config/containers/systemd/forgejo-server.container to the backup's tag
systemctl --user daemon-reload
```

## Upgrading PostgreSQL to a new major version

The repo uses PostgreSQL 16, the version Forgejo tests against
(Forgejo itself requires 14 or later). A new major version cannot read the old
data directory, so the data moves over as a dump into a fresh one:

```bash
systemctl --user stop forgejo-pod.service
podman exec forgejo-db pg_dump --username=forgejo --format=custom forgejo > forgejo.dump
systemctl --user stop forgejo-database-pod.service
mv <forgejo_storage_dir>/db <forgejo_storage_dir>/db-old && mkdir <forgejo_storage_dir>/db
# Change the Image= tag in forgejo-db.container (the Renovate pull request does
# this), deploy it, then:
systemctl --user daemon-reload
systemctl --user start forgejo-database-pod.service
podman exec -i forgejo-db pg_restore --username=forgejo --dbname=forgejo --no-owner < forgejo.dump
systemctl --user start forgejo-pod.service
```

From PostgreSQL 18 on, the image keeps its data in `/var/lib/postgresql/<major>/docker`,
so moving to 18 or later also changes the `Volume=` target in
`forgejo-db.container` to `/var/lib/postgresql`.

Once Forgejo works, remove `db-old`.

## Actions runner

The runner runs as its own user, with that user's podman: workflow jobs can
reach their own containers, but not Forgejo's or the database's. The files are
in `runner/`. The runner reaches Forgejo through `forgejo_root_url`, so it can
also run on another host.

As root on the runner host:

```bash
useradd -m -s /sbin/nologin -c "Forgejo Actions runner" forgejo-runner
# useradd assigns subordinate UID/GID ranges on most distributions; check
# /etc/subuid and /etc/subgid, or add them with usermod --add-subuids/--add-subgids.
loginctl enable-linger forgejo-runner
systemctl --user -M forgejo-runner@ enable --now podman.socket podman-auto-update.timer
install -d -o forgejo-runner -g forgejo-runner -m 0700 \
  ~forgejo-runner/data ~forgejo-runner/.config/containers/systemd
install -o forgejo-runner -g forgejo-runner -m 0644 \
  runner/.config/containers/systemd/* ~forgejo-runner/.config/containers/systemd/
```

Create a registration token in Forgejo (Site administration, Actions,
Runners), then register the runner and write its configuration:

```bash
runner() {
  sudo -u forgejo-runner XDG_RUNTIME_DIR=/run/user/$(id -u forgejo-runner) \
    podman run --rm --userns=keep-id:uid=1000,gid=1000 -w /data \
    -v ~forgejo-runner/data:/data:Z code.forgejo.org/forgejo/runner:13 forgejo-runner "$@"
}
runner register --no-interactive --instance https://git.example.com:3000 \
  --token <token> --name <runner name> \
  --labels docker:docker://data.forgejo.org/oci/node:20-bullseye
runner generate-config | sudo -u forgejo-runner tee ~forgejo-runner/data/runner.yaml > /dev/null
systemctl --user -M forgejo-runner@ daemon-reload
systemctl --user -M forgejo-runner@ start forgejo-runner.service
```
