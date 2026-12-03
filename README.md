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
| `db/` | PostgreSQL, one `<major>/docker` directory per major version |
| `backup/` | Database dumps, see below |
| `certs/`, `envoy/` | TLS certificate and Envoy config |
| `forgejo.env` | Settings passed to Forgejo, rendered from `templates/forgejo.env.j2` |

## Updates

`podman-auto-update.timer` pulls new images for every container with
`AutoUpdate=registry`. Image tags follow a major version (`17-rootless`,
`18`, `v1.40-latest`), so updates within it arrive automatically.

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

To restore a backup:

```bash
systemctl --user stop forgejo-pod.service
podman exec -i forgejo-db pg_restore --username=forgejo --dbname=forgejo \
  --clean --if-exists --no-owner < <forgejo_storage_dir>/backup/<timestamp>/forgejo-db.dump
cp <forgejo_storage_dir>/backup/<timestamp>/app.ini <forgejo_storage_dir>/data/custom/conf/app.ini
systemctl --user start forgejo-pod.service
```

## Upgrading PostgreSQL to a new major version

A new major version initializes an empty cluster beside the old one, so the
data moves over as a dump:

```bash
systemctl --user stop forgejo-pod.service
podman exec forgejo-db pg_dump --username=forgejo --format=custom forgejo > forgejo.dump
systemctl --user stop forgejo-database-pod.service
# Change the Image= tag in forgejo-db.container, deploy it, then:
systemctl --user daemon-reload
systemctl --user start forgejo-database-pod.service
podman exec -i forgejo-db pg_restore --username=forgejo --dbname=forgejo --no-owner < forgejo.dump
systemctl --user start forgejo-pod.service
```

Once Forgejo works, remove the old `db/<old major>/` directory.
