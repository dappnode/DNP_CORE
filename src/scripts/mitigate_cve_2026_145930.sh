#!/bin/bash
# Interim risk reduction for CVE-2026-145930 ("Dirty Wrap"), NOT a kernel fix.
# Blocks loading of the kernel `tls` module (kernel TLS offload). Userspace TLS/HTTPS
# is unaffected. If the module is in use, nothing is changed and "in-use" is reported.
# https://ubuntu.com/security/CVE-2026-145930
set -Eeuo pipefail

conf=/etc/modprobe.d/dappnode-cve-2026-145930.conf
state_dir=/var/lib/dappnode/cve-2026-145930
status_file=/usr/src/dappnode/DNCORE/security/cve-2026-145930.status

write_status() {
    mkdir -p "$(dirname "$status_file")"
    printf '%s\n' "$1" > "$status_file.tmp"
    mv "$status_file.tmp" "$status_file"
}

# A loadable module that is currently loaded exposes a refcnt; a built-in one does not.
tls_loaded() { [[ -e /sys/module/tls/refcnt ]]; }
tls_builtin() { [[ $(modinfo -F filename tls 2>/dev/null) == "(builtin)" ]]; }
blocked() { [[ -f "$conf" ]] && grep -qx 'install tls /bin/false' "$conf"; }

unload_tls() {
    tls_loaded || return 0
    # bonding without any bond device only pins tls as a dependency: drop it first.
    if [[ -d /sys/module/bonding && -z $(cat /sys/class/net/bonding_masters 2>/dev/null) ]]; then
        modprobe -r bonding 2>/dev/null || true
    fi
    modprobe -r tls 2>/dev/null || true
    ! tls_loaded
}

status() {
    if [[ -f "$state_dir/removed" ]]; then echo removed
    elif blocked && ! tls_loaded; then echo mitigated
    elif [[ -f "$status_file" ]]; then cat "$status_file"
    else echo not-installed
    fi
}

install() {
    # Respect an explicit administrator rollback, including future core restarts.
    [[ ! -f "$state_dir/removed" ]] || { echo 'Mitigation was explicitly removed; skipping'; return 0; }
    command -v modprobe >/dev/null
    if tls_builtin; then
        write_status unsupported-builtin
        echo 'tls is built into this kernel and cannot be blocked; a kernel update is required.'
        return 0
    fi
    # Block first so nothing can reload the module between unload and block.
    printf '# Managed by Dappnode: CVE-2026-145930 temporary mitigation\ninstall tls /bin/false\n' > "$conf.tmp"
    mv "$conf.tmp" "$conf"
    if ! unload_tls; then
        # In use (NIC driver, bond device or kTLS sockets). Leaving the block would
        # break that user at next boot, so roll back and change nothing.
        rm -f "$conf"
        write_status in-use
        echo "tls is in use (refcnt=$(cat /sys/module/tls/refcnt 2>/dev/null), holders: $(find /sys/module/tls/holders -mindepth 1 -maxdepth 1 -printf '%f ' 2>/dev/null)); host left untouched. A kernel update is required."
        return 0
    fi
    # Prove the block works: a load attempt must fail and leave the module absent.
    if modprobe tls 2>/dev/null || tls_loaded; then
        modprobe -r tls 2>/dev/null || true
        rm -f "$conf"
        echo 'Block did not take effect' >&2
        return 1
    fi
    write_status mitigated
    echo 'Temporary mitigation installed. The host still needs an official kernel fix.'
}

remove() {
    # Keep this sentinel so core does not reapply after an explicit rollback.
    touch "$state_dir/removed"
    rm -f "$conf"
    write_status removed
    echo 'Temporary mitigation removed. This does not verify kernel patch status.'
}

command=${1:-install}
case "$command" in
    install|status|remove) ;;
    *) echo "Usage: $0 {install|status|remove}" >&2; exit 2 ;;
esac
[[ $EUID == 0 ]] || { echo 'Must run on the host as root' >&2; exit 1; }
if [[ "$command" == status ]]; then status; exit 0; fi
mkdir -p "$state_dir"
chmod 700 "$state_dir"
exec 9>"$state_dir/lock"
flock -w 30 9
trap 'write_status failed' ERR
"$command"
