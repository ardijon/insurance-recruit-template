#!/usr/bin/env bash
# deploy-client.sh — deploy one customer's site to THEIR Cloudflare account.
#
# Usage:
#   CLOUDFLARE_API_TOKEN=... [TAVANA_ADMIN_PASSWORD=...] \
#     ./scripts/deploy-client.sh --domain example.ir \
#       [--worker NAME] [--db NAME] [--skip-dns] [--workers-dev-only] \
#       [--rotate-session-secret] \
#       [--changelog-url URL] [--deploy-hook-url URL]
#   Secrets are never accepted as command-line arguments. The admin
#   password is only needed on first install (or to rotate the recovery
#   password); later redeploys keep the existing Worker secrets.
#
# What it does:
#   1. Validates inputs + verifies the token (whoami).
#   2. Creates (or reuses) a D1 database for this customer.
#   3. Writes a temporary per-client config OUTSIDE the project (public
#      config only, no secrets) and deletes it when done.
#   4. Deploys the Worker, then sets ADMIN_PASSWORD / SESSION_SECRET as
#      Worker secrets only when missing (or on explicit rotation).
#   5. Ensures apex A + www CNAME records exist (proxied) unless --skip-dns.
#   6. Smoke-tests the workers.dev URL and prints a delivery summary.
#
# Notes:
#   - Never commit a secret. Pass the token via CLOUDFLARE_API_TOKEN env
#     and the admin password via TAVANA_ADMIN_PASSWORD env or hidden prompt.
#   - Bash + node + npx wrangler required. Run from the project root.
set -euo pipefail

TOKEN="${CLOUDFLARE_API_TOKEN:-}"
DOMAIN=""
ADMIN_PASSWORD="${TAVANA_ADMIN_PASSWORD:-}"
ROTATE_SESSION_SECRET=0
WORKER=""
DB=""
SKIP_DNS=0
WORKERS_DEV_ONLY=0
CHANGELOG_URL=""
DEPLOY_HOOK_URL=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --token|--admin-password)
      echo "ERROR: $1 is no longer accepted (secrets must not appear in shell history or the process list). Use CLOUDFLARE_API_TOKEN / TAVANA_ADMIN_PASSWORD env, or the hidden prompt." >&2; exit 1 ;;
    --domain) DOMAIN="$2"; shift 2 ;;
    --rotate-session-secret) ROTATE_SESSION_SECRET=1; shift ;;
    --worker) WORKER="$2"; shift 2 ;;
    --db) DB="$2"; shift 2 ;;
    --changelog-url) CHANGELOG_URL="$2"; shift 2 ;;
    --deploy-hook-url) DEPLOY_HOOK_URL="$2"; shift 2 ;;
    --skip-dns) SKIP_DNS=1; shift ;;
    --workers-dev-only) WORKERS_DEV_ONLY=1; shift ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done

[[ -z "$TOKEN" ]] && { echo "ERROR: CLOUDFLARE_API_TOKEN env is required." >&2; exit 1; }
if [[ "$WORKERS_DEV_ONLY" -eq 1 ]]; then
  [[ -n "$DOMAIN" ]] && { echo "ERROR: --workers-dev-only and --domain cannot be combined. Pick one." >&2; exit 1; }
  [[ -z "$WORKER" ]] && { echo "ERROR: --workers-dev-only needs --worker NAME (e.g. --worker tavana-p0d-test)." >&2; exit 1; }
  SKIP_DNS=1
else
  [[ -z "$DOMAIN" ]] && { echo "ERROR: --domain is required (e.g. example.ir), or use --workers-dev-only --worker NAME." >&2; exit 1; }
fi
if [[ -n "$ADMIN_PASSWORD" ]] && (( ${#ADMIN_PASSWORD} < 8 )); then
  echo "ERROR: admin password must be >= 8 chars." >&2; exit 1
fi

if [[ "$WORKERS_DEV_ONLY" -eq 1 ]]; then
  SLUG="$(echo "$WORKER" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9' '-')"
else
  SLUG="$(echo "$DOMAIN" | sed 's/\.[^.]*$//' | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9' '-')"
fi
WORKER="${WORKER:-manager-${SLUG}}"
DB="${DB:-manager_$(echo "$SLUG" | tr '-' '_')_db}"
SITE_LABEL="${DOMAIN:-$WORKER (workers.dev only)}"

export CLOUDFLARE_API_TOKEN="$TOKEN"
W="node ./node_modules/wrangler/bin/wrangler.js"

echo "==> 1/6 verifying token…"
ACCOUNT_ID="$($W whoami 2>/dev/null | grep -a -oE '[0-9a-f]{32}' | head -1)"
[[ -z "$ACCOUNT_ID" ]] && { echo "ERROR: token invalid or cannot list accounts. Check the token permissions." >&2; exit 1; }
export CLOUDFLARE_ACCOUNT_ID="$ACCOUNT_ID"
echo "    account: $ACCOUNT_ID"

echo "==> 2/6 ensuring D1 database '$DB'…"
DB_ID="$($W d1 list 2>/dev/null | grep -a -E "\| $DB " | grep -a -oE '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' | head -1 || true)"
if [[ -z "$DB_ID" ]]; then
  DB_ID="$($W d1 create "$DB" 2>&1 | grep -a -oE '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' | head -1)"
  [[ -z "$DB_ID" ]] && { echo "ERROR: could not create D1 database '$DB'." >&2; exit 1; }
  echo "    created: $DB_ID"
else
  echo "    reused:  $DB_ID"
fi

# Existing Worker secrets (names only). A missing Worker lists as none.
EXISTING_SECRETS="$($W secret list --name "$WORKER" 2>/dev/null || echo '[]')"
has_secret() { printf %s "$EXISTING_SECRETS" | node -e "let s='';process.stdin.on('data',d=>s+=d).on('end',()=>{try{const a=JSON.parse(s);process.exit(Array.isArray(a)&&a.some(x=>x&&x.name===process.argv[1])?0:1)}catch{process.exit(1)}})" "$1"; }
if ! has_secret ADMIN_PASSWORD && [[ -z "$ADMIN_PASSWORD" ]]; then
  if [[ -t 0 ]]; then
    read -r -s -p "Admin password for the new site: " ADMIN_PASSWORD; echo
    (( ${#ADMIN_PASSWORD} < 8 )) && { echo "ERROR: admin password must be >= 8 chars." >&2; exit 1; }
  else
    echo "ERROR: first install needs TAVANA_ADMIN_PASSWORD (no ADMIN_PASSWORD Worker secret exists yet)." >&2; exit 1
  fi
fi

echo "==> 3/6 writing temporary per-client config (outside the project)…"
PROJECT_DIR="$PWD"
TMPDIR_WORK="$(mktemp -d)"
trap 'rm -rf "$TMPDIR_WORK"' EXIT
CONFIG="$TMPDIR_WORK/wrangler.${WORKER}.toml"
SESSION_SECRET=""
if [[ "$ROTATE_SESSION_SECRET" -eq 1 ]] || ! has_secret SESSION_SECRET; then
  SESSION_SECRET="$(node -e "console.log(require('crypto').randomBytes(32).toString('hex'))")"
fi
APP_VERSION="$(node -p "require('./package.json').version")"
UPDATE_VARS=""
[[ -n "$CHANGELOG_URL" ]] && UPDATE_VARS="${UPDATE_VARS}
UPDATE_CHANGELOG_URL = \"$CHANGELOG_URL\""
[[ -n "$DEPLOY_HOOK_URL" ]] && UPDATE_VARS="${UPDATE_VARS}
UPDATE_DEPLOY_HOOK_URL = \"$DEPLOY_HOOK_URL\""
# releases.json must exist at build time — it is bundled into every install.
(npm run changelog >/dev/null 2>&1 || true)
ROUTES_BLOCK=""
if [[ "$WORKERS_DEV_ONLY" -eq 0 ]]; then
  ROUTES_BLOCK="[[routes]]
pattern = \"$DOMAIN/*\"
zone_name = \"$DOMAIN\"

[[routes]]
pattern = \"www.$DOMAIN/*\"
zone_name = \"$DOMAIN\"
"
fi
cat > "$CONFIG" <<EOF
# Temporary config generated by scripts/deploy-client.sh for $SITE_LABEL.
# Public config only — secrets are Worker secrets, never written here.
name = "$WORKER"
main = "$PROJECT_DIR/.open-next/worker.js"
compatibility_date = "2025-08-16"
compatibility_flags = ["nodejs_compat"]
workers_dev = true

[assets]
directory = "$PROJECT_DIR/.open-next/assets"
binding = "ASSETS"

[vars]
APP_ENV = "production"
DEMO_MODE = "false"
APP_VERSION = "$APP_VERSION"$UPDATE_VARS

[[d1_databases]]
binding = "DB"
database_name = "$DB"
database_id = "$DB_ID"

$ROUTES_BLOCK
[build]
command = "cd \"$PROJECT_DIR\" && npx @opennextjs/cloudflare build"
EOF

for secret_value in "$ADMIN_PASSWORD" "$SESSION_SECRET" "$TOKEN"; do
  if [[ -n "$secret_value" ]] && grep -qF -- "$secret_value" "$CONFIG"; then
    echo "ERROR: generated config contains a secret value — refusing to deploy." >&2; exit 1
  fi
done

echo "==> 4/6 deploying worker '$WORKER'… (takes a few minutes)"
$W deploy --config "$CONFIG" 2>&1 | tail -8
if [[ -n "$ADMIN_PASSWORD" ]]; then
  printf %s "$ADMIN_PASSWORD" | $W secret put ADMIN_PASSWORD --name "$WORKER" >/dev/null
  echo "    ADMIN_PASSWORD Worker secret set"
fi
if [[ -n "$SESSION_SECRET" ]]; then
  printf %s "$SESSION_SECRET" | $W secret put SESSION_SECRET --name "$WORKER" >/dev/null
  echo "    SESSION_SECRET Worker secret set (existing sessions invalidated if this was a rotation)"
fi

if [[ "$SKIP_DNS" -eq 0 ]]; then
  echo "==> 5/6 ensuring DNS records (apex A + www CNAME, proxied)…"
  ZONE_ID="$($W zone list 2>/dev/null | grep -a -E "\| $DOMAIN " | grep -a -oE '[0-9a-f]{32}' | head -1 || true)"
  if [[ -z "$ZONE_ID" ]]; then
    echo "    WARN: zone '$DOMAIN' not found in this account (nameservers may not be active yet). Skipping DNS; add records manually later."
  else
    have_apex="$($W dns records list --zone "$ZONE_ID" --name "$DOMAIN" 2>/dev/null | grep -a -cE '\| A ' || true)"
    [[ "$have_apex" -eq 0 ]] && $W dns records create --zone "$ZONE_ID" --type A --name "@" --content 192.0.2.1 --proxied >/dev/null && echo "    apex A created (proxied)" || echo "    apex A exists"
    have_www="$($W dns records list --zone "$ZONE_ID" --name "www.$DOMAIN" 2>/dev/null | grep -a -cE '\| CNAME ' || true)"
    [[ "$have_www" -eq 0 ]] && $W dns records create --zone "$ZONE_ID" --type CNAME --name "www" --content "$DOMAIN" --proxied >/dev/null && echo "    www CNAME created (proxied)" || echo "    www CNAME exists"
  fi
else
  echo "==> 5/6 skipped ($([[ "$WORKERS_DEV_ONLY" -eq 1 ]] && echo workers-dev-only || echo --skip-dns))"
fi

echo "==> 6/6 smoke test…"
WORKERS_URL="$($W deployments list --config "$CONFIG" 2>/dev/null | grep -a -oE 'https://[a-z0-9.-]+\.workers\.dev' | head -1 || true)"
if [[ -n "$WORKERS_URL" ]]; then
  CODE="$(curl -s -o /dev/null -w '%{http_code}' --max-time 30 "$WORKERS_URL/" || echo 000)"
  echo "    $WORKERS_URL -> HTTP $CODE"
else
  echo "    (workers.dev URL not detected; check dashboard)"
fi

echo ""
echo "================ DELIVERY SUMMARY ================"
if [[ "$WORKERS_DEV_ONLY" -eq 1 ]]; then
  echo "Site:      ${WORKERS_URL:-https://$WORKER.<account>.workers.dev}  (workers.dev only, no domain yet)"
  echo "Admin:     ${WORKERS_URL:-https://$WORKER.<account>.workers.dev}/admin"
  echo "Later:     re-run with --domain <domain> --worker $WORKER to attach a domain (same DB/secrets)."
else
  echo "Site:      https://$DOMAIN  (DNS may take up to a few hours)"
  echo "Admin:     https://$DOMAIN/admin  (password set by client)"
fi
echo "Worker:    $WORKER"
echo "D1:        $DB ($DB_ID)"
echo "Config:    temporary, deleted on exit (re-run this script to redeploy)"
if [[ -z "$CHANGELOG_URL" || -z "$DEPLOY_HOOK_URL" ]]; then
  echo "TODO: pass the missing update vars on the next run:"
  [[ -z "$CHANGELOG_URL" ]] && echo "  UPDATE_CHANGELOG_URL = \"https://<RELEASES_REPO raw>/releases.json (public releases feed)\""
  [[ -z "$DEPLOY_HOOK_URL" ]] && echo "  UPDATE_DEPLOY_HOOK_URL = \"<hosting redeploy hook for $SITE_LABEL>\""
  echo "  (or re-run with --changelog-url / --deploy-hook-url)"
fi
echo "=================================================="
echo "Tell the client to delete the API token after delivery."
