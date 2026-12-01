#!/usr/bin/env bash
# A script with a waiter that can match its own shell.
set -u
echo start
until ! pgrep -af worker-run >/dev/null; do
  sleep 1
done
echo done
