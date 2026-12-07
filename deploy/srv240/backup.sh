#!/usr/bin/env bash
# Back up Paperclip on srv240: PostgreSQL dump + PAPERCLIP_HOME (incl. secrets master.key).
# Usage: /srv/paperclip/backup.sh            (keeps the newest 14 backups)
set -euo pipefail
cd /srv/paperclip
ts=$(date +%Y%m%d-%H%M%S)
out=backups/$ts
mkdir -p "$out"
docker exec paperclip-db pg_dump -U paperclip -d paperclip -Fc > "$out/paperclip.pgdump"
# PAPERCLIP_HOME: files are owned by uid 1000 (inhand), so no sudo needed
tar -C data -czf "$out/paperclip-home.tgz" paperclip
cp .env "$out/env.backup"
chmod -R go-rwx "$out"
ls -1dt backups/*/ | tail -n +15 | xargs -r rm -rf
echo "backup written to /srv/paperclip/$out"
