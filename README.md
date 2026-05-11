# stunnel-koha

Multi-tenant `stunnel`-PSK setup for Koha boxes on Ubuntu 24.04.

A single Bash script that bootstraps `stunnel4` with a native templated systemd
unit (`stunnel4@<tenant>.service`), onboards Koha tenants with SIP ports
auto-discovered from each instance's `SIPconfig.xml`, and manages per-tenant
PSK files, configs, logs, and lifecycle (add / remove / rotate-psk / status).

The script is idempotent — safe to re-run on a half-configured box. It will
skip work that's already done and fix what's wrong.

## Why templated, not monolithic

Each tenant runs in its own `stunnel4` process. The trade-off is roughly
3 MB resident per tenant against:

- Restart blast radius limited to one tenant.
- Config parse errors fail only the affected tenant; others stay up.
- Per-tenant log files at `/var/log/stunnel4/<tenant>.log`.
- Per-tenant PSK rotation without touching neighbours.
- Per-tenant `systemctl enable/disable` for clean planned outages.

If memory pressure ever makes this expensive (unlikely below a few hundred
tenants per box), a single-process model with `include = /etc/stunnel/conf.d`
is the natural fallback — but you lose the isolation properties above.

## Requirements

- Ubuntu 24.04 LTS (should also work on 22.04; not tested on Debian).
- Koha-Common installed with at least one enabled instance under
  `/etc/koha/sites/<tenant>/`.
- Root (the script `die`s if not run via `sudo`).
- Packages: `stunnel4`, `libxml2-utils`, `openssl`, `iproute2` —
  the script installs any that are missing.

## Quick start

```bash
# Bootstrap the host (one-time, idempotent)
sudo ./stunnel-koha.sh init

# Onboard the first tenant — auto-discovers SIP ports from SIPconfig.xml,
# generates a fresh PSK, brings up MySQL + SIP tunnels in one shot
sudo ./stunnel-koha.sh add tenant1 --bind-ip 192.0.2.10

# Second tenant on the same host needs non-default external ports for all
# three tunnels to avoid bind collisions
sudo ./stunnel-koha.sh add tenant2 --bind-ip 192.0.2.10 \
    --mysql-port 3308 --sip-telnet-port 8025 --sip-raw-port 6003

# Inspect
sudo ./stunnel-koha.sh status
sudo ./stunnel-koha.sh show tenant1
```

The fresh-PSK printout from `add` is shown **once**. Copy it into the
tenant's client `psk.txt` immediately; it's not stored in plaintext anywhere
else, and `rotate-psk` is the only way to retrieve a working key after that.

### Why MySQL is bundled per-tenant, not host-wide

Each tenant receives a single PSK file from us and uses it across all the
tunnels they connect to. Their client-side `stunnel.conf` carries one
`PSKsecrets` path. So MySQL access has to ride on the same PSK as their
SIP access — which means a per-tenant MySQL listener authenticated by the
tenant's PSK, not a single host-wide MySQL listener with a shared key.

The trade-off is N MySQL listeners against the same MariaDB rather than
one. Resource cost is negligible (each listener is a stunnel `accept`
socket; the connections multiplex into the same MariaDB), and the win is
clean per-tenant key isolation: tenant1's PSK can't authenticate to
tenant2's MySQL listener even though both terminate at the same MariaDB.
SQL-level GRANTs still gate which databases each tenant's app credentials
can read.

If a tenant doesn't need MySQL through the tunnel — branch terminals
typically don't — pass `--no-mysql` to skip that section.

## Commands

### `init`

Installs packages, disables the LSB shim, creates `/etc/stunnel/conf.d/` and
`/var/log/stunnel4/`, writes the templated systemd unit at
`/etc/systemd/system/stunnel4@.service`, replaces the package-shipped
`/etc/logrotate.d/stunnel4` with one that knows how to HUP the templated
instances, and cleans up legacy artefacts (a monolithic
`/etc/stunnel/stunnel.conf` with service sections is backed up to
`stunnel.conf.pre-templated.<timestamp>`; redundant
`/etc/tmpfiles.d/stunnel4.conf` and `/etc/logrotate.d/stunnel-koha` —
the latter from a buggy earlier revision of this script — are removed).

### `add <tenant> --bind-ip <IP> [opts]`

Onboards a Koha tenant. Required: `--bind-ip`. Optional flags:

| Flag | Default | Meaning |
|---|---|---|
| `--mysql-port PORT`      | `3307` | External port for the MySQL tunnel |
| `--sip-telnet-port PORT` | `8024` | External port for the SIP telnet management tunnel |
| `--sip-raw-port PORT`    | `6002` | External port for the SIP/2 RAW tunnel |
| `--no-mysql`             | —      | Skip the MySQL section for this tenant |
| `--psk-identity ID`      | tenant name | PSK identity for this tenant |

Local SIP ports (the `connect` targets) are read from
`/etc/koha/sites/<tenant>/SIPconfig.xml` — both `transport="telnet"` and
`transport="RAW"` services. The XPath uses `local-name()` so the acs-config
default namespace doesn't interfere. The MySQL `connect` target is fixed at
`127.0.0.1:3306`.

If `/etc/stunnel/psk-<tenant>.txt` doesn't exist, the script generates a fresh
64-byte random key with `openssl rand -hex 64`, prompts for the identity if
running interactively (default: tenant name), writes the file `0600`-owned by
`stunnel4`, and prints the key to stderr **once** for copying to the client.
Re-running `add` for an existing tenant will reuse the existing PSK, never
overwrite it. Use `rotate-psk` to change the key.

If the resulting `<tenant>.conf` matches what's already on disk, the script
skips the restart. Otherwise it writes the new conf and restarts the service.

### `remove <tenant>`

Disables and stops `stunnel4@<tenant>.service`, removes
`/etc/stunnel/conf.d/<tenant>.conf`. Leaves the PSK and log files in place
(operator decides when to delete; the warning lines tell you the paths).

### `status`

Lists all `stunnel4@*.service` units with their state, all listeners owned by
`stunnel4` processes, and all configs in `/etc/stunnel/conf.d/`.

### `show <tenant>`

Dumps the tenant's conf, the last 10 lines of `systemctl status`, and the last
10 lines of its log file.

### `rotate-psk <tenant>`

Generates a new 64-byte key while preserving the existing identity, backs up
the old PSK file to `psk-<tenant>.txt.bak.<timestamp>`, restarts the service,
and prints the new key for distribution to the client.

## File layout

```
/etc/systemd/system/stunnel4@.service          templated unit
/etc/logrotate.d/stunnel4                      our policy (replaces package's)
/etc/stunnel/
    conf.d/
        tenant1.conf                           per-tenant config (mysql + SIP)
        tenant2.conf
    psk-tenant1.txt                            per-tenant PSK (0600)
    psk-tenant2.txt
/var/log/stunnel4/
    tenant1.log                                per-tenant log
    tenant2.log
/run/stunnel4/
    tenant1/stunnel.pid                        per-tenant runtime dir
    tenant2/stunnel.pid                        (created by RuntimeDirectory=)
```

The unit hardens each instance with `NoNewPrivileges=yes`,
`ProtectSystem=strict`, `ProtectHome=yes`, `PrivateTmp=yes`, and
`ReadWritePaths=` limited to the log and run dirs. `User=stunnel4` /
`Group=stunnel4` mean the conf must **not** contain `setuid` / `setgid`
directives — those would attempt a no-op privilege drop and fail.

## Client side

The tenant's client (Windows or Linux) gets a single `psk.txt` containing one
`identity:key` line, and a single `stunnel.conf` whose three sections all
reference that same file. This mirrors the server side, where one
`psk-<tenant>.txt` is the `PSKsecrets` for all of that tenant's listeners.

```ini
client = yes
debug  = 5
output = stunnel.log

[mysql]
accept     = 127.0.0.1:3306
connect    = 192.0.2.10:3307
PSKsecrets = C:\Program Files (x86)\stunnel\config\psk.txt
ciphers    = PSK

[sip2_telnet]
accept     = 127.0.0.1:8023
connect    = 192.0.2.10:8024
PSKsecrets = C:\Program Files (x86)\stunnel\config\psk.txt
ciphers    = PSK

[sip2_raw]
accept     = 127.0.0.1:6001
connect    = 192.0.2.10:6002
PSKsecrets = C:\Program Files (x86)\stunnel\config\psk.txt
ciphers    = PSK
```

Local accept ports on the client are arbitrary and don't have to match the
server's local destinations. If the tenant doesn't use direct MySQL access
(branch-only deployments often don't), drop the `[mysql]` section on the
client and use `--no-mysql` on the server-side `add` to keep the conf
minimal.

## Log rotation

Installed by `init` at `/etc/logrotate.d/stunnel4` — this **replaces** the
file shipped by the `stunnel4` Debian/Ubuntu package, which would otherwise
collide on the same `/var/log/stunnel4/*.log` glob and trigger logrotate's
"duplicate log entry" error. The package's `postrotate` calls
`/etc/init.d/stunnel4 reopen-logs`, which only knows about the LSB shim's
single PID file and can't HUP our per-tenant instances; ours iterates the
PID files under `/run/stunnel4/*/stunnel.pid` instead.

Policy:

- `/var/log/stunnel4/*.log` rotated daily, 14 days retained, gzipped with
  `delaycompress`, new files created `0640 stunnel4 stunnel4`.
- `postrotate` sends `SIGHUP` to every running per-tenant stunnel via the
  PID files under `/run/stunnel4/*/stunnel.pid`. SIGHUP makes stunnel
  reopen its log file (and re-read its config — harmless side effect, same
  as `systemctl reload`). `sharedscripts` ensures one HUP per instance per
  rotation cycle, regardless of how many of its log files were touched.

Dry-run rotation without actually rotating:

```bash
sudo logrotate -d /etc/logrotate.d/stunnel4
```

Force a rotation now (e.g. for testing):

```bash
sudo logrotate -f /etc/logrotate.d/stunnel4
ls -la /var/log/stunnel4/
```

After a forced rotate, confirm stunnel reopened its log fd by tailing the
new file while opening a fresh connection — new entries should land in the
new file, not in the rotated `.log.1`.

Note: on `apt upgrade` of the `stunnel4` package, dpkg may prompt about the
modified conffile. Keep the local version (`N` or `O` depending on the
prompt phrasing — the option that means "keep currently-installed").

## Firewall

For each tenant, open all three external ports inbound from that tenant's
client site egress IP:

```bash
sudo ufw allow from <CLIENT_PUBLIC_IP> to 192.0.2.10 proto tcp port 3307
sudo ufw allow from <CLIENT_PUBLIC_IP> to 192.0.2.10 proto tcp port 8024
sudo ufw allow from <CLIENT_PUBLIC_IP> to 192.0.2.10 proto tcp port 6002
```

For a second tenant on the same host, swap the port numbers for whatever
you passed to that tenant's `add` command. Never expose stunnel-PSK ports
to the open internet — PSK is symmetric and a brute-force surface. The TLS
layer is fine, but you don't want unauthenticated peers tying up worker
slots.

## Troubleshooting

### `stunnel4@<tenant>.service` won't start

Check the per-tenant log first:

```bash
sudo tail -n 30 /var/log/stunnel4/<tenant>.log
sudo systemctl status stunnel4@<tenant>.service --no-pager
```

Common causes:

- **Local SIP server isn't running** — `s_connect: connect 127.0.0.1:<port>: Connection refused`. Run `sudo koha-restart-sip <tenant>` and verify with `ss -ltnp | grep <port>`.
- **External port already bound** — `bind: Address already in use`. Pick different `--mysql-port` / `--sip-*-port` values.
- **PSK file unreadable by `stunnel4` user** — `Error reading PSK file`. The script chowns/chmods on every `add`, but if the file was created externally, run `chown stunnel4:stunnel4 /etc/stunnel/psk-<tenant>.txt && chmod 0600 /etc/stunnel/psk-<tenant>.txt`.

### Listener bound but client gets `Connection reset`

Almost always: server-side `connect` target isn't listening, **or** the local
SIP service is on a port other than what `SIPconfig.xml` advertises (e.g. an
older SIPconfig was loaded and the running daemon is still on the old port).
Restart SIP with `koha-restart-sip <tenant>` and re-run `stunnel-koha.sh add
<tenant> --bind-ip <IP>` to regenerate the conf with the discovered ports.

### PSK identity mismatch

`No PSK identity found in PSK secrets file`. The client's `psk.txt` must
contain a line `<identity>:<key>` whose identity matches one in the server's
`/etc/stunnel/psk-<tenant>.txt`. The script's `add` output prints both
identity and key on first generation; `rotate-psk` reprints them on rotation.

### Auto-discovery fails

`Couldn't parse telnet port from /etc/koha/sites/<tenant>/SIPconfig.xml`.
The script expects services declared as
`<service port="127.0.0.1:NNNN/tcp/IPv4" transport="telnet|RAW" .../>`.
If the file uses a non-standard structure, fix the XML or pass discovered
ports explicitly (would require a small script edit — not currently a flag).

### Boot-time failure ("specified the pid=" / inactive after reboot)

This was the old LSB-shim symptom. If `init` ran successfully, this should be
gone — the native unit creates `/run/stunnel4/<tenant>/` itself via
`RuntimeDirectory=` with no boot-order dependency on `systemd-tmpfiles-setup`.
Confirm you're running the templated unit and not the legacy shim:

```bash
systemctl cat stunnel4@<tenant>.service | head -1
# Expected: # /etc/systemd/system/stunnel4@.service
# (NOT a generated unit from systemd-sysv-generator)
```

## Migrating from a monolithic stunnel.conf

If a host already has tenants configured in a single
`/etc/stunnel/stunnel.conf`:

1. `sudo ./stunnel-koha.sh init` — backs up the old monolithic file to
   `stunnel.conf.pre-templated.<timestamp>`, replaces the package's
   logrotate config, and disables the LSB shim.
2. For each tenant, copy the existing PSK content into
   `/etc/stunnel/psk-<tenant>.txt` so `add` reuses it instead of
   generating a new one — preserves the client's existing key.
3. `sudo ./stunnel-koha.sh add <tenant> --bind-ip <IP> [...]` for each.
4. Compare listeners with `ss -ltnp` against the backed-up conf to confirm
   parity, then update the firewall if external port numbering changed.

There is a brief cutover window between step 1 (monolith stops) and the last
`add` (templated instances all running). Schedule accordingly.

## Limitations

- IPv4 only. The bind-IP sanity check uses `ip -4 addr`; an IPv6 listener
  would need a code tweak.
- No port-allocation map. The operator picks `--mysql-port` and
  `--sip-*-port` per tenant; collisions are caught by `systemctl start`
  failing loudly, not pre-validated.
- Single MySQL connect target (`127.0.0.1:3306`). If a tenant points at a
  different MariaDB instance (rare on a Koha box), edit the generated conf
  manually after `add`, or skip MySQL with `--no-mysql` and write that
  section by hand.
- No client-side config emission. The script tells you the PSK and the port
  numbers; it doesn't generate a `stunnel.conf` for the client.
