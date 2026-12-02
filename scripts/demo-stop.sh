#!/usr/bin/env bash
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
for f in anvil ui; do
  [ -f "$ROOT/.demo/$f.pid" ] && kill "$(cat "$ROOT/.demo/$f.pid")" 2>/dev/null || true
  rm -f "$ROOT/.demo/$f.pid"
done
pkill -f "anvil --port 8545" 2>/dev/null || true
pkill -f "vite --mode demo" 2>/dev/null || true
echo "demo stopped"
