#!/bin/bash
PROJECT="$(cd "$(dirname "$0")/.." && pwd)"
exec /usr/bin/python3 "$PROJECT/mac-service/server.py"
