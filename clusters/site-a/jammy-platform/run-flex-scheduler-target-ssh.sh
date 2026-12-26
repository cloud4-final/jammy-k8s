#!/bin/sh
set -eu
test "$1" = ssh
shift
case "$1" in daji@jammy-load|daji@jammy-d1) ;; *) exit 2 ;; esac
exec /usr/bin/ssh -T -F "$HOME/.local/share/jammy-operator-flex/target-ssh-config" "$@"
