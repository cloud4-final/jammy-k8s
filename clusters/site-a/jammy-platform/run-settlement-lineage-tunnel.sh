#!/bin/sh
set -eu

config="$HOME/.config/jammy-dr/ssh-config"
host=cp-a1

/usr/bin/ssh -T -F "$config" -o BatchMode=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=8 "$host" '
    set -eu
    umask 077
    path="$HOME/.local/share/jammy-operator-lineage"
    install -d -m 700 "$path"
    socket="$path/catalog.sock"
    if test -S "$socket"; then
        if ss -xlH | awk -v path="$socket" '\''$5 == path { found = 1 } END { exit !found }'\''; then
            exit 1
        fi
        unlink "$socket"
    fi
'

exec /usr/bin/ssh -NT -F "$config" -o BatchMode=yes -o StrictHostKeyChecking=yes \
    -o ExitOnForwardFailure=yes -o ConnectTimeout=8 -o ServerAliveInterval=20 -o ServerAliveCountMax=3 \
    -R /home/daji/.local/share/jammy-operator-lineage/catalog.sock:127.0.0.1:8585 "$host"
