#!/usr/bin/env bash

read -r -p "MAC address: " mac

# Remove common separators and convert to uppercase.
compact=${mac//:/}
compact=${compact//-/}
compact=${compact^^}

if [[ ! $compact =~ ^[0-9A-F]{12}$ ]]; then
  echo "Invalid MAC address: $mac" >&2
  exit 1
fi

echo "$compact"
