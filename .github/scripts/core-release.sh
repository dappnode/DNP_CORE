#!/usr/bin/env bash
# Plans and gates releases of the core package from on-chain state.
#
#   core-release.sh plan    Point every pin at the latest on-chain version of its
#                           package and work out the next core version.
#   core-release.sh check   Decide whether the checked-out commit should be released,
#                           and refuse a release that nodes could not install.
#
# The chain is the source of truth. Nodes install whatever the package's APM repo
# returns, and a GitHub release exists before its version is published on-chain, so
# GitHub releases are never used to choose a pin.
#
# Needs: bash, jq, curl and cast (Foundry).
#
# Environment (all optional):
#   RPC_URL            Ethereum mainnet RPC.
#   IPFS_GATEWAY       Gateway used to read the manifest of the on-chain core.
#   MANIFEST, COMPOSE  Paths of the files to read and rewrite.
#   plan:  BUMP        auto | patch | minor | major. Core version bump; auto is patch.
#          OVERRIDES   Space-separated name=version pairs, e.g. "dappmanager=0.2.133".
#                      Pins a version instead of the on-chain latest.
#          FORCE       true to plan a release even when no pin changed.
#          PR_BODY_FILE  Where to write the pull request description.
#   check: ALLOW_UNPUBLISHED  true to release with pins that are not on-chain yet.
set -euo pipefail

RPC_URL="${RPC_URL:-https://web3.dappnode.net}"
IPFS_GATEWAY="${IPFS_GATEWAY:-https://gateway.ipfs.dappnode.io}"
MANIFEST="${MANIFEST:-dappnode_package.json}"
COMPOSE="${COMPOSE:-docker-compose.yml}"

REGISTRY_SUFFIX=".dnp.dappnode.eth"
SEMVER_RE='^[0-9]+\.[0-9]+\.[0-9]+$'
PIN_SECTIONS='("dependencies", "optionalDependencies")'

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

log() { echo "$*" >&2; }
die() {
    log "ERROR: $*"
    exit 1
}

# Writes a step output when running in GitHub Actions and always logs it.
output() {
    if [ -n "${GITHUB_OUTPUT:-}" ]; then
        echo "$1=$2" >>"$GITHUB_OUTPUT"
    fi
    log "output: $1=$2"
}

is_semver() { [[ "$1" =~ $SEMVER_RE ]]; }

# Prints -1, 0 or 1.
semver_cmp() {
    local IFS=.
    # shellcheck disable=SC2206 # splitting on the dots is the point
    local a=($1) b=($2) i
    for i in 0 1 2; do
        if [ "${a[$i]}" -lt "${b[$i]}" ]; then
            echo -1
            return
        fi
        if [ "${a[$i]}" -gt "${b[$i]}" ]; then
            echo 1
            return
        fi
    done
    echo 0
}

# Prints none, patch, minor, major or downgrade for a change from $1 to $2.
bump_kind() {
    local order
    order="$(semver_cmp "$1" "$2")"
    if [ "$order" = 0 ]; then
        echo none
        return
    fi
    if [ "$order" = 1 ]; then
        echo downgrade
        return
    fi
    local IFS=.
    # shellcheck disable=SC2206
    local a=($1) b=($2)
    if [ "${a[0]}" != "${b[0]}" ]; then
        echo major
    elif [ "${a[1]}" != "${b[1]}" ]; then
        echo minor
    else
        echo patch
    fi
}

next_version() {
    local IFS=.
    # shellcheck disable=SC2206
    local v=($1)
    case "$2" in
        patch) echo "${v[0]}.${v[1]}.$((v[2] + 1))" ;;
        minor) echo "${v[0]}.$((v[1] + 1)).0" ;;
        major) echo "$((v[0] + 1)).0.0" ;;
        *) die "unknown bump type '$2'" ;;
    esac
}

kind_rank() {
    case "$1" in
        none) echo 0 ;;
        patch) echo 1 ;;
        minor) echo 2 ;;
        major) echo 3 ;;
        *) die "unknown bump kind '$1'" ;;
    esac
}

max_kind() {
    if [ "$(kind_rank "$1")" -ge "$(kind_rank "$2")" ]; then echo "$1"; else echo "$2"; fi
}

# Prints the address of a package's APM repo, resolved through ENS.
repo_address() {
    local name="$1" cache="$WORK_DIR/address-$1" out attempt
    if [ -s "$cache" ]; then
        cat "$cache"
        return
    fi
    for attempt in 1 2 3; do
        if out="$(cast resolve-name "$name" --rpc-url "$RPC_URL" 2>&1)" && [[ "$out" =~ ^0x[0-9a-fA-F]{40}$ ]]; then
            echo "$out" | tee "$cache"
            return
        fi
        if grep -q "ens name not found" <<<"$out"; then
            log "ERROR: $name has no APM repo on mainnet"
            return 1
        fi
        sleep $((attempt * 2))
    done
    log "ERROR: could not resolve $name through $RPC_URL: $out"
    return 1
}

# Runs a version getter on a package's APM repo. Prints "<version> <contentURI>", or
# REVERTED when the call reverts, which is how the repo says a version does not exist.
# Fails on anything else, so an RPC outage is never read as "not published".
apm_call() {
    local name="$1" address out attempt version uri
    shift
    address="$(repo_address "$name")" || return 1
    for attempt in 1 2 3; do
        out="$(cast call "$address" "$@" --rpc-url "$RPC_URL" 2>&1)" || true
        if [[ "$(sed -n 1p <<<"$out")" =~ ^\[[0-9]+,\ [0-9]+,\ [0-9]+\]$ ]]; then
            version="$(sed -n 1p <<<"$out" | tr -d '[] ' | tr ',' '.')"
            uri="$(cast to-ascii "$(sed -n 3p <<<"$out")")"
            echo "$version $uri"
            return
        fi
        if grep -q "execution reverted" <<<"$out"; then
            echo REVERTED
            return
        fi
        sleep $((attempt * 2))
    done
    log "ERROR: call to the APM repo of $name failed through $RPC_URL: $out"
    return 1
}

# Prints "<version> <contentURI>" of the latest on-chain version. Callers run it in a
# command substitution, where a failure cannot stop the script, so they must check that
# the version they read is one.
apm_latest() {
    local result
    result="$(apm_call "$1" 'getLatest()(uint16[3],address,bytes)')" || return 1
    if [ "$result" = REVERTED ]; then
        log "ERROR: $1 has no version published on-chain"
        return 1
    fi
    echo "$result"
}

# Succeeds when the exact version is published on-chain.
apm_has_version() {
    local result
    result="$(apm_call "$1" 'getBySemanticVersion(uint16[3])(uint16[3],address,bytes)' "[${2//./,}]")" ||
        die "could not check whether $1 $2 is on-chain"
    [ "$result" != REVERTED ]
}

# Prints the manifest of the core version that is currently on-chain.
fetch_onchain_manifest() {
    local uri="$1" manifest
    manifest="$(curl -fsSL --retry 4 --retry-all-errors --max-time 60 "${IPFS_GATEWAY%/}${uri}/dappnode_package.json")" ||
        die "could not read the on-chain core manifest at ${uri} from ${IPFS_GATEWAY}"
    jq -e '.name and .version' >/dev/null <<<"$manifest" || die "the on-chain core manifest at ${uri} is not valid"
    echo "$manifest"
}

# Lists the pins of a manifest as "<section> <name> <version>" lines.
list_pins() {
    jq -r "$PIN_SECTIONS as \$s | (.[\$s] // {}) | to_entries[] | \"\(\$s) \(.key) \(.value)\""
}

# Rewrites a file through sed, so the manifest keeps its formatting. Callers confirm
# the result with jq.
rewrite() {
    local file="$1" expression="$2" tmp
    tmp="$(mktemp "$WORK_DIR/rewrite.XXXXXX")"
    sed -E "$expression" "$file" >"$tmp"
    cat "$tmp" >"$file"
}

set_pin() {
    local name="${1//./\\.}" version="$2"
    rewrite "$MANIFEST" "s/(\"${name}\"[[:space:]]*:[[:space:]]*\")[^\"]*(\")/\\1${version}\\2/"
}

set_core_version() {
    local name="$1" version="$2"
    rewrite "$MANIFEST" "s/^(  \"version\"[[:space:]]*:[[:space:]]*\")[^\"]*(\")/\\1${version}\\2/"
    rewrite "$COMPOSE" "s/(image:[[:space:]]*${name//./\\.}:)[0-9]+\\.[0-9]+\\.[0-9]+/\\1${version}/"
}

compose_image_version() {
    local name="${1//./\\.}"
    sed -nE "s/^[[:space:]]*image:[[:space:]]*${name}:([0-9]+\\.[0-9]+\\.[0-9]+)[[:space:]]*$/\\1/p" "$COMPOSE"
}

# Prints the override for a package, matched by full or short name. Prints nothing
# when there is none.
override_for() {
    local name="$1" pair
    for pair in ${OVERRIDES:-}; do
        if [ "${pair%%=*}" = "$name" ] || [ "${pair%%=*}${REGISTRY_SUFFIX}" = "$name" ]; then
            echo "${pair#*=}"
            return
        fi
    done
}

cmd_plan() {
    local bump="${BUMP:-auto}" force="${FORCE:-false}"
    local body_file="${PR_BODY_FILE:-$WORK_DIR/pr-body.md}"
    local core_name chain_version chain_uri chain_manifest

    case "$bump" in auto | patch | minor | major) ;; *) die "BUMP must be auto, patch, minor or major" ;; esac

    core_name="$(jq -r .name "$MANIFEST")"
    read -r chain_version chain_uri <<<"$(apm_latest "$core_name")"
    is_semver "$chain_version" || die "could not read the latest on-chain version of $core_name"
    chain_manifest="$(fetch_onchain_manifest "$chain_uri")"
    log "On-chain core: $chain_version ($chain_uri)"

    local pair override_name
    for pair in ${OVERRIDES:-}; do
        override_name="${pair%%=*}"
        [[ "$pair" == *=* ]] || die "override '$pair' is not name=version"
        is_semver "${pair#*=}" || die "override '$pair' is not an exact version"
        jq -e --arg n "$override_name" --arg f "${override_name}${REGISTRY_SUFFIX}" \
            "[$PIN_SECTIONS as \$s | (.[\$s] // {}) | keys[]] | index(\$n) or index(\$f)" "$MANIFEST" >/dev/null ||
            die "override '$pair' names a package that the manifest does not pin"
    done

    local release=false required_kind=none optional_kind=none unpublished="" rows=""
    local section name local_pin chain_pin target kind note label
    while read -r section name local_pin; do
        chain_pin="$(jq -r --arg s "$section" --arg n "$name" '.[$s][$n] // empty' <<<"$chain_manifest")"
        note=""
        target="$(override_for "$name")"
        if [ -n "$target" ]; then
            note="pinned by hand"
            if ! apm_has_version "$name" "$target"; then
                note="pinned by hand, **not on-chain yet**"
                unpublished="${unpublished}${name}@${target} "
            fi
        else
            read -r target _ <<<"$(apm_latest "$name")"
        fi
        is_semver "$target" || die "could not read the latest on-chain version of $name"

        kind="$(bump_kind "${chain_pin:-0.0.0}" "$target")"
        [ "$kind" != downgrade ] || die "$name $target is lower than $chain_pin, which the on-chain core already pins"
        if [ -z "$chain_pin" ]; then
            note="${note:+$note, }new in this release"
        fi
        if [ "$target" != "$chain_pin" ]; then
            release=true
        fi
        if [ "$section" = dependencies ]; then
            required_kind="$(max_kind "$required_kind" "$kind")"
            label=required
        else
            optional_kind="$(max_kind "$optional_kind" "$kind")"
            label=optional
        fi
        if [ "$local_pin" != "$target" ]; then
            set_pin "$name" "$target"
        fi
        rows="${rows}| ${name%"$REGISTRY_SUFFIX"} | ${label} | ${chain_pin:-none} | ${target} | ${kind} | ${note} |"$'\n'
        log "$name: on-chain core pins ${chain_pin:-nothing}, target $target ($kind)"
    done < <(list_pins <"$MANIFEST")

    # A package the on-chain core pins and this manifest no longer does.
    while read -r section name chain_pin; do
        if ! jq -e --arg s "$section" --arg n "$name" '.[$s][$n]' "$MANIFEST" >/dev/null; then
            release=true
            rows="${rows}| ${name%"$REGISTRY_SUFFIX"} | removed | ${chain_pin} | none | none | no longer pinned |"$'\n'
        fi
    done < <(list_pins <<<"$chain_manifest")

    if [ "$force" = true ]; then
        release=true
    fi

    local core_bump=none version="$chain_version"
    if [ "$release" = true ]; then
        core_bump="$bump"
        if [ "$core_bump" = auto ]; then
            core_bump=patch
        fi
        version="$(next_version "$chain_version" "$core_bump")"
    fi
    set_core_version "$core_name" "$version"

    # Confirm the sed rewrites landed where jq reads them.
    [ "$(jq -r .version "$MANIFEST")" = "$version" ] || die "could not set the manifest version to $version"
    [ "$(compose_image_version "$core_name")" = "$version" ] || die "could not set the compose image tag to $version"
    while read -r section name local_pin; do
        is_semver "$local_pin" || die "$name is pinned to '$local_pin' after the rewrite"
    done < <(list_pins <"$MANIFEST")

    local node_kind auto_update
    node_kind="$(max_kind "$core_bump" "$required_kind")"
    if [ "$node_kind" = patch ]; then
        auto_update="Nodes with system auto-updates enabled install it by themselves, 24 to 48 hours after it is on-chain."
    else
        auto_update="**Nodes will not auto-update to this release**: auto-updates only apply when every package in the update moves by a patch. Users have to update by hand."
    fi

    {
        if [ "$release" = true ]; then
            echo "Core **${chain_version} → ${version}** (${core_bump})."
        else
            echo "No release. This only brings the manifest in line with core **${chain_version}**, which is already on-chain."
        fi
        echo
        echo "| Package | Kind | On-chain core ${chain_version} | This manifest | Change | Note |"
        echo "| --- | --- | --- | --- | --- | --- |"
        printf '%s' "$rows"
        echo
        if [ "$release" = true ]; then
            echo "Update type for nodes: **${node_kind}**. ${auto_update}"
            if [ "$optional_kind" = minor ] || [ "$optional_kind" = major ]; then
                echo
                echo "An optional package moves by a ${optional_kind} version, so nodes that have it installed will not auto-update either."
            fi
            if [ -n "$unpublished" ]; then
                echo
                echo "**Pins that are not on-chain yet:** ${unpublished% }. Nodes cannot install this core until they are published. The release workflow refuses to build it on merge; run it by hand with \`allow_unpublished_pins\`, and sign those packages before core."
            fi
            echo
            echo "Merging this pull request builds core ${version} and creates its GitHub pre-release with the signing link."
        fi
        echo
        echo "Pins default to the latest version published on-chain. This pull request is rewritten whenever that changes."
    } >"$body_file"

    output release "$release"
    output version "$version"
    output body_file "$body_file"
    if [ "$release" = true ]; then
        output title "chore(release): core ${version}"
    else
        output title "chore: sync manifest with on-chain core ${chain_version}"
    fi
    log "----"
    cat "$body_file" >&2
}

cmd_check() {
    local allow="${ALLOW_UNPUBLISHED:-false}"
    local core_name version chain_version chain_uri chain_manifest

    core_name="$(jq -r .name "$MANIFEST")"
    version="$(jq -r .version "$MANIFEST")"
    is_semver "$version" || die "manifest version '$version' is not an exact version"
    read -r chain_version chain_uri <<<"$(apm_latest "$core_name")"
    is_semver "$chain_version" || die "could not read the latest on-chain version of $core_name"
    log "On-chain core: $chain_version. Manifest: $version."

    if [ "$version" = "$chain_version" ]; then
        log "Core $version is already on-chain. Nothing to release."
        output release false
        return
    fi
    if [ "$(semver_cmp "$version" "$chain_version")" = -1 ]; then
        log "The manifest says $version but core $chain_version is on-chain. Merge the sync pull request; nothing to release."
        output release false
        return
    fi

    # The APM repo only accepts the next patch, minor or major of its latest version.
    local bump="" candidate
    for candidate in patch minor major; do
        if [ "$(next_version "$chain_version" "$candidate")" = "$version" ]; then
            bump="$candidate"
        fi
    done
    [ -n "$bump" ] || die "manifest version $version is not the next patch, minor or major after on-chain $chain_version"

    [ "$(compose_image_version "$core_name")" = "$version" ] ||
        die "the image tag in $COMPOSE does not match manifest version $version"

    # Updating the dappmanager kills the process that runs the update, so it goes last.
    jq -e --arg core "$core_name" '.runOrder[-2:] == [$core, "dappmanager.dnp.dappnode.eth"]' "$MANIFEST" >/dev/null ||
        die "runOrder must end with $core_name and then dappmanager.dnp.dappnode.eth"

    chain_manifest="$(fetch_onchain_manifest "$chain_uri")"
    local section name pin chain_pin unpublished=""
    while read -r section name pin; do
        # Nodes resolve anything that is not an exact version to the latest one.
        is_semver "$pin" || die "$name is pinned to '$pin'; pins must be exact versions"
        chain_pin="$(jq -r --arg s "$section" --arg n "$name" '.[$s][$n] // empty' <<<"$chain_manifest")"
        if [ -n "$chain_pin" ] && [ "$(semver_cmp "$pin" "$chain_pin")" = -1 ]; then
            die "$name $pin is lower than $chain_pin, which the on-chain core already pins"
        fi
        if apm_has_version "$name" "$pin"; then
            log "$name $pin: on-chain"
        else
            log "$name $pin: NOT on-chain"
            unpublished="${unpublished}${name}@${pin} "
        fi
    done < <(list_pins <"$MANIFEST")
    unpublished="${unpublished% }"

    if [ -n "$unpublished" ] && [ "$allow" != true ]; then
        die "not published on-chain: $unpublished. Nodes could not install this core. Publish them first, or run the release by hand with allow_unpublished_pins."
    fi

    output release true
    output bump "$bump"
    output version "$version"
    output unpublished "$unpublished"
}

for tool in jq curl cast; do
    command -v "$tool" >/dev/null || die "$tool is required"
done
[ -f "$MANIFEST" ] || die "$MANIFEST not found"
[ -f "$COMPOSE" ] || die "$COMPOSE not found"

case "${1:-}" in
    plan) cmd_plan ;;
    check) cmd_check ;;
    *) die "usage: $0 plan|check" ;;
esac
