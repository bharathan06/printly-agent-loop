#!/bin/bash
# Mints a local app token (HS256 JWT, sub = email) signed with ADMINS_JWT_SECRET from the API's
# gitignored configs/local.env, exactly like internal/admins/service/token.go. Local use only.
# Usage: dev-token.sh [email]   (default local-admin@example.com, seeded per LOCAL_RUN.md)
set -euo pipefail
API_DIR=/home/bharathan/projects/printly-admin/printly-admin-api
email="${1:-local-admin@example.com}"
secret=$(grep -E '^ADMINS_JWT_SECRET=' "$API_DIR/configs/local.env" | head -1 | cut -d= -f2-)
[[ -n "$secret" ]] || { echo "ADMINS_JWT_SECRET missing in $API_DIR/configs/local.env" >&2; exit 1; }
b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }
header=$(printf '%s' '{"alg":"HS256","typ":"JWT"}' | b64url)
claims=$(printf '{"sub":"%s","iat":%s}' "$email" "$(date +%s)" | b64url)
sig=$(printf '%s' "$header.$claims" | openssl dgst -binary -sha256 -hmac "$secret" | b64url)
printf '%s.%s.%s\n' "$header" "$claims" "$sig"
