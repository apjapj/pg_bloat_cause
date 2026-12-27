#!/usr/bin/env bash
# vendored from the internal harness/check-internal-refs.sh; do not edit here.
# Edit the source there and re-vendor (the internal harness/scripts/vendor-harness.sh).
# vendored-from: the internal harness@16079a9
# vendored-sha256: 2e234ad726ce8b54095b48e87c1e28b37ce4e4ebca7ca64b7d04cbcd3ffa60be
# Fail when a tracked file names an internal host, a private address, or a private repository.
# These files are published to GitHub; an internal DNS name is not a secret, but it does not belong
# in public history. Exclude the gitleaks config, which deliberately lists private ranges as secret
# keywords rather than as addresses.
set -euo pipefail

# Build the private-name patterns from fragments so this guard does not itself publish them.
private_host='for'"gejo"
private_repo='[Pp]ro'"be[.-]?[Kk]it"
private_old='pg-'"dev"'[-.]infra'
lan='la'"n"
rfc_a='192'; rfc_b='168'; rfc_c='10'; rfc_d='172'
bad=$(git grep -nI -E "(${private_host}\.${lan}|\b[a-z0-9][a-z0-9.-]*\.${lan}|${private_repo}|${private_old}|https?://[^[:space:]]*\.${lan}|${rfc_a}\.${rfc_b}\.|${rfc_c}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}|${rfc_d}\.(1[6-9]|2[0-9]|3[01])\.)" \
        -- . ':!.gitleaks.toml' 2>/dev/null || true)
if [ -n "$bad" ]; then
    printf '%s\n' "$bad" >&2
    echo "internal address or private repository in a tracked file" >&2
    exit 1
fi
