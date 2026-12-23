#!/usr/bin/env bash
# Run the phone player on this machine's LAN address. Use --setup on a fresh Mint clone.
set -euo pipefail
umask 077
cd "$(dirname "$0")"
export PATH="$PWD/.venv/bin:$PATH"

if [[ ${1:-} == --setup ]]; then
    if [[ ! -x .venv/bin/python ]]; then
        python3 -m venv .venv
    fi
    .venv/bin/python -m pip install -r backend/requirements.txt 'deno>=2.3,<3'
    if [[ ! -e backend/.env && ! -e .env && -z ${JWT_SECRET_KEY:-} ]]; then
        .venv/bin/python -c 'import secrets; print("JWT_SECRET_KEY=" + secrets.token_urlsafe(48))' > backend/.env
    fi
    users=$(cd backend && python -c 'from database import db; print(db.get_connection().execute("SELECT COUNT(*) FROM users").fetchone()[0])')
    if [[ "$users" == 0 ]]; then
        echo "Set a new myMusic password for $(id -un)."
        .venv/bin/python backend/scripts/create_user.py --username "$(id -un)"
    fi
fi

if [[ ! -x .venv/bin/uvicorn || ! -x .venv/bin/yt-dlp ]]; then
    echo "Run ./listen.sh --setup first. See docs/MOBILE_SETUP.md." >&2
    exit 1
fi
for tool in ffmpeg ffprobe; do
    "$tool" -version >/dev/null || { echo "Install FFmpeg with sudo apt install ffmpeg" >&2; exit 1; }
done

# Read the local routing table without contacting a remote host.
host=${MYMUSIC_HOST:-$(ip -4 route show default | awk '{for (i=1;i<NF;i++) if ($i=="src") {print $(i+1); exit}}')}
if [[ -z "$host" ]]; then
    echo "Set MYMUSIC_HOST to the computer's Wi-Fi or Ethernet IPv4 address." >&2
    exit 1
fi
port=${MYMUSIC_PORT:-8000}
echo "Open http://$host:$port/player/ on your phone."
exec .venv/bin/python -m uvicorn app:app --app-dir backend --host "$host" --port "$port" --no-access-log
