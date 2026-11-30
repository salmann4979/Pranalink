#!/usr/bin/env bash
# Usage: ./run.sh   (creates .venv on first run, loads .env if present)
set -e
cd "$(dirname "$0")"
[ -d .venv ] || python3 -m venv .venv
source .venv/bin/activate
pip install -q -r requirements.txt
if [ -f .env ]; then set -a; source .env; set +a; fi
exec uvicorn main:app --host 0.0.0.0 --port 8001 --reload
