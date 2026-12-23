#!/bin/sh
# Block the kernel tls module as an interim mitigation for CVE-2026-145930; not a kernel fix.
set -eu
docker run --rm --privileged --pid=host alpine:3.18.2 \
    nsenter -t 1 -m -u -n -i /bin/bash \
    /usr/src/dappnode/DNCORE/scripts/upgrade/mitigate_cve_2026_145930.sh install
