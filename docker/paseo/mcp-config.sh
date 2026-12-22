#!/bin/bash
set -euo pipefail

# Make daemon.mcpServer in config.json match Git on every start. jq keeps every
# other key. Paseo 0.22 added the key. Paseo 0.21 refuses to start when it is
# present, so on an older base image this script removes it instead. That makes
# a rollback a one-line change of the base image tag in the Dockerfile.
umask 077

config="${PASEO_HOME:-$HOME/.paseo}/config.json"
host="${PASEO_HOSTNAMES:-}"
host="${host%%,*}"
if [ -z "$host" ]; then
  echo "[paseo] WARNING: PASEO_HOSTNAMES is not set. MCP Server settings not changed." >&2
  exit 0
fi

version="$(jq -r .version /opt/paseo/packages/server/package.json)"
if [ "$(printf '%s\n%s\n' 0.22.0 "$version" | sort -V | head -n1)" = 0.22.0 ]; then
  supported=1
  # shellcheck disable=SC2016 # $url is a jq variable
  filter='.daemon.mcpServer = ((.daemon.mcpServer // {}) * {enabled: true, publicUrl: $url, auth: {oauth: true, bearerTokens: true}})'
else
  supported=0
  filter='del(.daemon.mcpServer)'
fi

if [ ! -f "$config" ]; then
  [ "$supported" = 1 ] || exit 0
  mkdir -p "$(dirname "$config")"
  echo '{"version":1}' > "$config"
fi

tmp="$(mktemp "$config.XXXXXX")"
if ! jq --arg url "https://$host" "$filter" "$config" > "$tmp"; then
  rm -f "$tmp"
  echo "[paseo] WARNING: cannot read $config. MCP Server settings not changed." >&2
  exit 0
fi
if cmp -s "$config" "$tmp"; then
  rm -f "$tmp"
else
  mv "$tmp" "$config"
  echo "[paseo] MCP Server settings written to $config (Paseo $version)."
fi
