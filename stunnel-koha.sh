#!/usr/bin/env bash
#
# stunnel-koha.sh — multi-tenant stunnel-PSK setup for Koha boxes (Ubuntu 24.04)
#
# Bootstraps stunnel4 with a native templated systemd unit (stunnel4@<tenant>.service)
# and onboards Koha tenants with auto-discovered SIP ports from
# /etc/koha/sites/<tenant>/SIPconfig.xml. Per-tenant PSK files. Idempotent.
#
# Usage:
#   sudo ./stunnel-koha.sh init
#   sudo ./stunnel-koha.sh add tenant1 --bind-ip 192.0.2.10
#   sudo ./stunnel-koha.sh add tenant2 --bind-ip 192.0.2.10 \
#        --mysql-port 3308 --sip-telnet-port 8025 --sip-raw-port 6003
#   sudo ./stunnel-koha.sh status
#   sudo ./stunnel-koha.sh show tenant1
#   sudo ./stunnel-koha.sh rotate-psk tenant1
#   sudo ./stunnel-koha.sh remove tenant1
#
# Each tenant gets ONE PSK file (/etc/stunnel/psk-<tenant>.txt) covering all
# of their tunnels — MySQL + SIP — so the client end uses a single
# stunnel.conf with one PSKsecrets path. Second-and-later tenants on the
# same host need non-default external ports to avoid bind collisions.

set -euo pipefail

# ----------------------------------------------------------------------------
# Constants
# ----------------------------------------------------------------------------
STUNNEL_USER="stunnel4"
STUNNEL_GROUP="stunnel4"
CONF_DIR="/etc/stunnel/conf.d"
PSK_DIR="/etc/stunnel"
LOG_DIR="/var/log/stunnel4"
UNIT_FILE="/etc/systemd/system/stunnel4@.service"
LOGROTATE_FILE="/etc/logrotate.d/stunnel4"   # replaces the package's file
LSB_SERVICE="stunnel4.service"
KOHA_SITES_DIR="/etc/koha/sites"

DEFAULT_MYSQL_PORT=3307
DEFAULT_SIP_TELNET_PORT=8024
DEFAULT_SIP_RAW_PORT=6002

# ----------------------------------------------------------------------------
# Output helpers
# ----------------------------------------------------------------------------
if [[ -t 2 ]]; then
    C_RST=$'\033[0m'; C_B=$'\033[1m'
    C_R=$'\033[31m'; C_G=$'\033[32m'; C_Y=$'\033[33m'; C_BL=$'\033[34m'
else
    C_RST="" C_B="" C_R="" C_G="" C_Y="" C_BL=""
fi

info() { printf "%s[+]%s %s\n" "$C_BL" "$C_RST" "$*" >&2; }
ok()   { printf "%s[OK]%s %s\n" "$C_G"  "$C_RST" "$*" >&2; }
warn() { printf "%s[!]%s %s\n"  "$C_Y"  "$C_RST" "$*" >&2; }
err()  { printf "%s[x]%s %s\n"  "$C_R"  "$C_RST" "$*" >&2; }
die()  { err "$*"; exit 1; }

require_root() { [[ $EUID -eq 0 ]] || die "Run as root (sudo)"; }

# ----------------------------------------------------------------------------
# usage
# ----------------------------------------------------------------------------
usage() {
    cat <<EOF
Usage: $0 <command> [args]

Commands:
  init                          Bootstrap base infra (idempotent)
  add <tenant> [opts]           Onboard a Koha tenant
  remove <tenant>               Disable + remove tenant config
  status                        List all tunnels
  show <tenant>                 Show tenant config + service status
  rotate-psk <tenant>           Rotate PSK key (preserves identity)

Options for 'add':
  --bind-ip IP                  LAN IP to bind external listeners on (REQUIRED)
  --mysql-port PORT             External MySQL port      (default: ${DEFAULT_MYSQL_PORT})
  --sip-telnet-port PORT        External SIP telnet port (default: ${DEFAULT_SIP_TELNET_PORT})
  --sip-raw-port PORT           External SIP raw port    (default: ${DEFAULT_SIP_RAW_PORT})
  --no-mysql                    Skip MySQL tunnel section for this tenant
  --psk-identity ID             PSK identity             (default: tenant name)

A tenant gets one PSK file (/etc/stunnel/psk-<tenant>.txt) covering all of
their tunnels. On the same host, second-and-later tenants must pick
non-default --mysql-port / --sip-*-port values to avoid bind collisions.
EOF
}

# ----------------------------------------------------------------------------
# init: install + native templated unit
# ----------------------------------------------------------------------------
ensure_packages() {
    local pkgs=(stunnel4 libxml2-utils openssl iproute2)
    local missing=()
    local p
    for p in "${pkgs[@]}"; do
        dpkg -s "$p" >/dev/null 2>&1 || missing+=("$p")
    done
    if (( ${#missing[@]} > 0 )); then
        info "Installing: ${missing[*]}"
        apt-get update -qq
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${missing[@]}"
    else
        ok "Packages already installed"
    fi
}

disable_lsb() {
    # The Debian package's LSB shim exposes stunnel4.service via systemd-sysv-generator.
    # We replace it with our own native unit at /etc/systemd/system/stunnel4@.service
    # (templated). The unsuffixed stunnel4.service from the LSB shim should not be active.
    if systemctl is-active --quiet "$LSB_SERVICE" 2>/dev/null; then
        local frag
        frag=$(systemctl show -p FragmentPath --value "$LSB_SERVICE" 2>/dev/null || true)
        if [[ "$frag" == */generator/* || "$frag" == */init.d/* ]]; then
            info "Stopping LSB-shim $LSB_SERVICE"
            systemctl stop "$LSB_SERVICE" || true
        fi
    fi
    if [[ -x /usr/sbin/update-rc.d ]] && ls /etc/rc*.d/S*stunnel4 >/dev/null 2>&1; then
        info "Removing LSB rc.d symlinks"
        update-rc.d stunnel4 disable >/dev/null 2>&1 || true
    fi
    if [[ -f /etc/default/stunnel4 ]]; then
        # Belt-and-braces: the LSB script reads ENABLED= on older variants.
        sed -i 's/^ENABLED=1/ENABLED=0/' /etc/default/stunnel4 2>/dev/null || true
    fi
}

ensure_dirs() {
    install -d -m 0755 "$CONF_DIR"
    install -d -o "$STUNNEL_USER" -g "$STUNNEL_GROUP" -m 0750 "$LOG_DIR"
}

write_template_unit() {
    local tmp
    tmp=$(mktemp)
    cat >"$tmp" <<'EOF'
[Unit]
Description=stunnel TLS tunnel (instance %i)
Documentation=man:stunnel(8)
After=network-online.target
Wants=network-online.target

[Service]
Type=forking
User=stunnel4
Group=stunnel4
RuntimeDirectory=stunnel4/%i
RuntimeDirectoryMode=0755
PIDFile=/run/stunnel4/%i/stunnel.pid
ExecStart=/usr/bin/stunnel4 /etc/stunnel/conf.d/%i.conf
ExecReload=/bin/kill -HUP $MAINPID
Restart=on-failure
RestartSec=5

# Hardening
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
ReadWritePaths=/var/log/stunnel4 /run/stunnel4

[Install]
WantedBy=multi-user.target
EOF
    if [[ -f "$UNIT_FILE" ]] && cmp -s "$tmp" "$UNIT_FILE"; then
        ok "Unit already current: $UNIT_FILE"
        rm -f "$tmp"
        return
    fi
    install -m 0644 "$tmp" "$UNIT_FILE"
    rm -f "$tmp"
    systemctl daemon-reload
    ok "Installed unit: $UNIT_FILE"
}

write_logrotate_conf() {
    # Per-tenant log files at /var/log/stunnel4/<tenant>.log. SIGHUP makes
    # stunnel reopen its log file (it also re-reads config, which is harmless
    # — same effect as `systemctl reload`). sharedscripts means postrotate
    # runs once per rotation cycle, not once per file, which matters because
    # we want one HUP per running stunnel instance regardless of how many of
    # its log files were rotated this round.
    local tmp
    tmp=$(mktemp)
    cat >"$tmp" <<'EOF'
# Managed by stunnel-koha.sh — do not edit by hand.
/var/log/stunnel4/*.log {
    daily
    rotate 14
    compress
    delaycompress
    missingok
    notifempty
    create 0640 stunnel4 stunnel4
    sharedscripts
    postrotate
        for pidfile in /run/stunnel4/*/stunnel.pid; do
            [ -f "$pidfile" ] || continue
            pid=$(cat "$pidfile" 2>/dev/null) || continue
            kill -HUP "$pid" 2>/dev/null || true
        done
    endscript
}
EOF
    if [[ -f "$LOGROTATE_FILE" ]] && cmp -s "$tmp" "$LOGROTATE_FILE"; then
        ok "logrotate config already current: $LOGROTATE_FILE"
        rm -f "$tmp"
        return
    fi
    install -m 0644 "$tmp" "$LOGROTATE_FILE"
    rm -f "$tmp"
    ok "Installed logrotate: $LOGROTATE_FILE"
}

cleanup_legacy() {
    # tmpfiles entry — superseded by RuntimeDirectory= in the unit
    if [[ -f /etc/tmpfiles.d/stunnel4.conf ]]; then
        rm -f /etc/tmpfiles.d/stunnel4.conf
        ok "Removed redundant /etc/tmpfiles.d/stunnel4.conf"
    fi
    # An older revision of this script used /etc/logrotate.d/stunnel-koha
    # in addition to the package's stunnel4 file, which produces a
    # "duplicate log entry" error from logrotate. Remove it.
    if [[ -f /etc/logrotate.d/stunnel-koha ]]; then
        rm -f /etc/logrotate.d/stunnel-koha
        ok "Removed legacy /etc/logrotate.d/stunnel-koha (replaced by ${LOGROTATE_FILE})"
    fi
    # Old monolithic /etc/stunnel/stunnel.conf — back it up if it has services
    if [[ -f /etc/stunnel/stunnel.conf ]] && grep -qE '^\[' /etc/stunnel/stunnel.conf; then
        local bak="/etc/stunnel/stunnel.conf.pre-templated.$(date +%Y%m%d-%H%M%S)"
        mv /etc/stunnel/stunnel.conf "$bak"
        warn "Backed up legacy /etc/stunnel/stunnel.conf -> $bak"
        warn "  re-onboard its services with: $0 add <tenant> ..."
    fi
}

cmd_init() {
    require_root
    info "Bootstrapping stunnel4 templated setup"
    ensure_packages
    disable_lsb
    ensure_dirs
    cleanup_legacy
    write_template_unit
    write_logrotate_conf
    ok "Bootstrap complete. Next: $0 add <tenant> --bind-ip <IP>"
}

# ----------------------------------------------------------------------------
# SIP port discovery from Koha SIPconfig.xml
# ----------------------------------------------------------------------------
discover_sip_ports() {
    # Sets globals SIP_TELNET_PORT and SIP_RAW_PORT
    local tenant="$1"
    local cfg="${KOHA_SITES_DIR}/${tenant}/SIPconfig.xml"

    [[ -r "$cfg" ]] || die "Cannot read $cfg (is the Koha instance '$tenant' enabled?)"

    # local-name() XPath sidesteps the default acs-config namespace.
    # port attribute looks like "127.0.0.1:8023/tcp/IPv4" — strip to bare port.
    local raw_t raw_r
    raw_t=$(xmllint --xpath 'string(//*[local-name()="service"][@transport="telnet"]/@port)' "$cfg" 2>/dev/null || true)
    raw_r=$(xmllint --xpath 'string(//*[local-name()="service"][@transport="RAW"]/@port)'    "$cfg" 2>/dev/null || true)

    SIP_TELNET_PORT="${raw_t#*:}"; SIP_TELNET_PORT="${SIP_TELNET_PORT%%/*}"
    SIP_RAW_PORT="${raw_r#*:}";    SIP_RAW_PORT="${SIP_RAW_PORT%%/*}"

    [[ "$SIP_TELNET_PORT" =~ ^[0-9]+$ ]] || die "Couldn't parse telnet port from $cfg"
    [[ "$SIP_RAW_PORT"    =~ ^[0-9]+$ ]] || die "Couldn't parse RAW port from $cfg"
}

# ----------------------------------------------------------------------------
# add: onboard a tenant
# ----------------------------------------------------------------------------
generate_psk() {
    local psk_file="$1" identity="$2"
    local key
    key=$(openssl rand -hex 64)   # 64 random bytes -> 128 hex chars
    umask 077
    printf '%s:%s\n' "$identity" "$key" >"$psk_file"
    chown "${STUNNEL_USER}:${STUNNEL_GROUP}" "$psk_file"
    chmod 0600 "$psk_file"
    PSK_KEY_FOR_DISPLAY="$key"
}

write_tenant_conf() {
    local conf="$1" tenant="$2" bind_ip="$3"
    local mysql_port="$4" sip_telnet_port="$5" sip_raw_port="$6"
    local psk_file="$7" no_mysql="$8"
    local sip_t_local="$9" sip_r_local="${10}"

    local tmp
    tmp=$(mktemp)
    {
        cat <<EOF
; /etc/stunnel/conf.d/${tenant}.conf
; Managed by stunnel-koha.sh — re-running 'add ${tenant}' overwrites this file.
; Generated: $(date -Iseconds)

pid    = /run/stunnel4/${tenant}/stunnel.pid
debug  = 4
output = ${LOG_DIR}/${tenant}.log

EOF
        if [[ "$no_mysql" != "1" ]]; then
            cat <<EOF
[${tenant}_mysql]
accept     = ${bind_ip}:${mysql_port}
connect    = 127.0.0.1:3306
PSKsecrets = ${psk_file}
ciphers    = PSK

EOF
        fi
        cat <<EOF
[${tenant}_sip2_telnet]
accept     = ${bind_ip}:${sip_telnet_port}
connect    = 127.0.0.1:${sip_t_local}
PSKsecrets = ${psk_file}
ciphers    = PSK

[${tenant}_sip2_raw]
accept     = ${bind_ip}:${sip_raw_port}
connect    = 127.0.0.1:${sip_r_local}
PSKsecrets = ${psk_file}
ciphers    = PSK
EOF
    } >"$tmp"

    if [[ -f "$conf" ]] && cmp -s "$tmp" "$conf"; then
        ok "Config unchanged: $conf"
        rm -f "$tmp"
        return 1   # signal "no change"
    fi
    install -o root -g "$STUNNEL_GROUP" -m 0640 "$tmp" "$conf"
    rm -f "$tmp"
    ok "Wrote config: $conf"
    return 0
}

cmd_add() {
    require_root

    local tenant="" bind_ip=""
    local mysql_port=$DEFAULT_MYSQL_PORT
    local sip_telnet_port=$DEFAULT_SIP_TELNET_PORT
    local sip_raw_port=$DEFAULT_SIP_RAW_PORT
    local no_mysql=0
    local psk_identity=""

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --bind-ip)         bind_ip="$2"; shift 2 ;;
            --mysql-port)      mysql_port="$2"; shift 2 ;;
            --sip-telnet-port) sip_telnet_port="$2"; shift 2 ;;
            --sip-raw-port)    sip_raw_port="$2"; shift 2 ;;
            --no-mysql)        no_mysql=1; shift ;;
            --psk-identity)    psk_identity="$2"; shift 2 ;;
            -h|--help)         usage; exit 0 ;;
            -*) die "Unknown option: $1" ;;
            *)
                [[ -z "$tenant" ]] || die "Unexpected argument: $1"
                tenant="$1"; shift
                ;;
        esac
    done

    [[ -n "$tenant"  ]] || { usage; die "Missing <tenant>"; }
    [[ -n "$bind_ip" ]] || die "Missing --bind-ip"
    [[ "$tenant" =~ ^[a-zA-Z0-9_-]+$ ]] || die "Tenant name must match [a-zA-Z0-9_-]"
    [[ -f "$UNIT_FILE" ]] || die "Templated unit not installed. Run: $0 init"

    if ! ip -o -4 addr show | awk '{print $4}' | cut -d/ -f1 | grep -qx "$bind_ip"; then
        warn "Bind IP $bind_ip is not configured on any local interface (continuing anyway)"
    fi

    [[ -d "${KOHA_SITES_DIR}/${tenant}" ]] \
        || warn "No Koha instance dir at ${KOHA_SITES_DIR}/${tenant} (continuing)"

    discover_sip_ports "$tenant"
    info "Discovered for ${tenant}: SIP telnet=127.0.0.1:${SIP_TELNET_PORT}  SIP raw=127.0.0.1:${SIP_RAW_PORT}"

    # PSK
    local psk_file="${PSK_DIR}/psk-${tenant}.txt"
    local psk_was_generated=0
    if [[ ! -f "$psk_file" ]]; then
        if [[ -z "$psk_identity" ]]; then
            if [[ -t 0 ]]; then
                read -rp "PSK identity for ${tenant} [${tenant}]: " psk_identity || true
                psk_identity="${psk_identity:-$tenant}"
            else
                psk_identity="$tenant"
            fi
        fi
        info "Generating fresh PSK (identity: ${psk_identity}, 64 random bytes)"
        generate_psk "$psk_file" "$psk_identity"
        psk_was_generated=1
        ok "PSK written: $psk_file"
    else
        chown "${STUNNEL_USER}:${STUNNEL_GROUP}" "$psk_file"
        chmod 0600 "$psk_file"
        local existing_id
        existing_id=$(awk -F: 'NR==1{print $1; exit}' "$psk_file" || true)
        ok "PSK exists: $psk_file (identity: ${existing_id:-?})"
        [[ -n "$psk_identity" && "$psk_identity" != "$existing_id" ]] \
            && warn "Requested identity '$psk_identity' differs from existing '$existing_id' — keeping existing"
    fi

    # Config
    local conf="${CONF_DIR}/${tenant}.conf"
    local conf_changed=0
    if write_tenant_conf "$conf" "$tenant" "$bind_ip" \
                         "$mysql_port" "$sip_telnet_port" "$sip_raw_port" \
                         "$psk_file" "$no_mysql" \
                         "$SIP_TELNET_PORT" "$SIP_RAW_PORT"; then
        conf_changed=1
    fi

    # Service
    local svc="stunnel4@${tenant}.service"
    systemctl enable "$svc" >/dev/null 2>&1 || true
    if systemctl is-active --quiet "$svc"; then
        if [[ $conf_changed -eq 1 ]]; then
            info "Restarting $svc (config changed)"
            systemctl restart "$svc"
        else
            ok "$svc already running with current config"
        fi
    else
        info "Starting $svc"
        systemctl start "$svc"
    fi

    sleep 1
    if ! systemctl is-active --quiet "$svc"; then
        err "$svc failed to start"
        systemctl status "$svc" --no-pager || true
        [[ -f "${LOG_DIR}/${tenant}.log" ]] && tail -n 30 "${LOG_DIR}/${tenant}.log"
        die "Aborted"
    fi
    ok "$svc is active"

    # Listeners
    local grep_re=":(${sip_telnet_port}|${sip_raw_port})\b"
    [[ "$no_mysql" != "1" ]] && grep_re=":(${mysql_port}|${sip_telnet_port}|${sip_raw_port})\b"
    ss -ltnp | grep -E "$grep_re" >&2 \
        || warn "No matching listeners; check ${LOG_DIR}/${tenant}.log"

    # Summary
    cat >&2 <<EOF

${C_B}Tenant '${tenant}' onboarded${C_RST}
  Bind IP:        ${bind_ip}
$([[ "$no_mysql" != "1" ]] && printf "  MySQL:          %s -> 127.0.0.1:3306\n" "$mysql_port")
  SIP2 telnet:    ${sip_telnet_port} -> 127.0.0.1:${SIP_TELNET_PORT}
  SIP2 raw:       ${sip_raw_port} -> 127.0.0.1:${SIP_RAW_PORT}
  PSK file:       ${psk_file}
  Config:         ${conf}
  Log:            ${LOG_DIR}/${tenant}.log
  Service:        ${svc}

Firewall: open inbound TCP $([[ "$no_mysql" != "1" ]] && echo -n "${mysql_port}, ")${sip_telnet_port}, ${sip_raw_port} to ${bind_ip}
EOF

    if [[ $psk_was_generated -eq 1 ]]; then
        cat >&2 <<EOF

${C_B}${C_Y}===== CLIENT-SIDE PSK (copy to client psk.txt) =====${C_RST}
${psk_identity}:${PSK_KEY_FOR_DISPLAY}
${C_B}${C_Y}====================================================${C_RST}
This is shown ONCE. Save it now.
EOF
    fi
}

# ----------------------------------------------------------------------------
# remove
# ----------------------------------------------------------------------------
cmd_remove() {
    require_root
    local tenant="${1:-}"
    [[ -n "$tenant" ]] || die "Usage: $0 remove <tenant>"

    local svc="stunnel4@${tenant}.service"
    if systemctl list-unit-files "$svc" --no-legend 2>/dev/null | grep -q .; then
        systemctl disable --now "$svc" >/dev/null 2>&1 || true
        ok "Disabled $svc"
    fi

    if [[ -f "${CONF_DIR}/${tenant}.conf" ]]; then
        rm -f "${CONF_DIR}/${tenant}.conf"
        ok "Removed ${CONF_DIR}/${tenant}.conf"
    fi

    [[ -f "${PSK_DIR}/psk-${tenant}.txt" ]] \
        && warn "PSK kept: ${PSK_DIR}/psk-${tenant}.txt  (delete manually if desired)"
    [[ -f "${LOG_DIR}/${tenant}.log" ]] \
        && warn "Log kept: ${LOG_DIR}/${tenant}.log"

    ok "Tenant '$tenant' removed"
}

# ----------------------------------------------------------------------------
# status
# ----------------------------------------------------------------------------
cmd_status() {
    echo "=== stunnel4@*.service ==="
    systemctl list-units 'stunnel4@*.service' --no-pager --no-legend --all 2>/dev/null \
        | awk '{printf "  %-40s  %s  %s\n", $1, $3, $4}' || echo "  (none)"
    echo
    echo "=== Listeners owned by stunnel4 ==="
    ss -ltnp 2>/dev/null | awk '/stunnel4/{print "  " $0}' || echo "  (none)"
    echo
    echo "=== Configs in ${CONF_DIR} ==="
    if compgen -G "${CONF_DIR}/*.conf" >/dev/null; then
        ls -la "${CONF_DIR}"/*.conf
    else
        echo "  (none)"
    fi
}

# ----------------------------------------------------------------------------
# show
# ----------------------------------------------------------------------------
cmd_show() {
    local tenant="${1:-}"
    [[ -n "$tenant" ]] || die "Usage: $0 show <tenant>"
    local conf="${CONF_DIR}/${tenant}.conf"
    [[ -f "$conf" ]] || die "No config for tenant '$tenant'"

    echo "=== ${conf} ==="
    cat "$conf"
    echo
    echo "=== systemctl status stunnel4@${tenant}.service ==="
    systemctl status "stunnel4@${tenant}.service" --no-pager --lines=10 || true
    echo
    echo "=== Last 10 log lines ==="
    [[ -f "${LOG_DIR}/${tenant}.log" ]] && tail -n 10 "${LOG_DIR}/${tenant}.log" || echo "  (no log yet)"
}

# ----------------------------------------------------------------------------
# rotate-psk
# ----------------------------------------------------------------------------
cmd_rotate_psk() {
    require_root
    local tenant="${1:-}"
    [[ -n "$tenant" ]] || die "Usage: $0 rotate-psk <tenant>"

    local psk_file="${PSK_DIR}/psk-${tenant}.txt"
    [[ -f "$psk_file" ]] || die "No PSK file: $psk_file"

    local identity
    identity=$(awk -F: 'NR==1{print $1; exit}' "$psk_file")
    [[ -n "$identity" ]] || die "Cannot parse identity from $psk_file"

    local bak="${psk_file}.bak.$(date +%Y%m%d-%H%M%S)"
    cp -p "$psk_file" "$bak"
    chmod 0600 "$bak"

    generate_psk "$psk_file" "$identity"
    systemctl restart "stunnel4@${tenant}.service"

    ok "PSK rotated for ${tenant}. Old key backed up: $bak"
    cat >&2 <<EOF

${C_B}${C_Y}===== NEW CLIENT-SIDE PSK =====${C_RST}
${identity}:${PSK_KEY_FOR_DISPLAY}
${C_B}${C_Y}===============================${C_RST}
Update the client's psk.txt and restart its stunnel.
EOF
}

# ----------------------------------------------------------------------------
# Dispatch
# ----------------------------------------------------------------------------
cmd="${1:-}"
[[ $# -gt 0 ]] && shift || true
case "$cmd" in
    init)         cmd_init        "$@" ;;
    add)          cmd_add         "$@" ;;
    remove|rm|del)cmd_remove      "$@" ;;
    status|ls)    cmd_status      "$@" ;;
    show)         cmd_show        "$@" ;;
    rotate-psk)   cmd_rotate_psk  "$@" ;;
    -h|--help|help|"") usage ;;
    *) usage; die "Unknown command: $cmd" ;;
esac
