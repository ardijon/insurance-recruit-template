#!/usr/bin/env bash
# provision-client.sh — one-command sale: create + configure + deploy a buyer site.
#
# Usage:
#   TAVANA_ADMIN_PASSWORD=... CLOUDFLARE_API_TOKEN=... \
#     ./scripts/provision-client.sh --slug <slug> --domain <domain> \
#       [--hosting cloudflare|vercel|vps|shared] [--org tavana-clients] \
#       [--workers-dev-only]
#   The admin password may also be typed at a hidden prompt. Secrets are
#   never accepted as command-line arguments (shell history / process list).
#
# What it does:
#   1. Creates org repo from the template (private) + topic tavana-client.
#   2. Sets repo secrets (ADMIN_PASSWORD, SESSION_SECRET, CLOUDFLARE_* if cloudflare).
#   3. Creates D1 (+ note KV) via wrangler when a CF token is available.
#   4. Generates + commits buyer wrangler.toml (per deploy-client.sh conventions).
#   5. Triggers initial deploy (push or workflow_dispatch) and prints a summary.
#
# Notes:
#   - Never commit a secret. The buyer wrangler.toml contains only public
#     config; ADMIN_PASSWORD / SESSION_SECRET live in GitHub Secrets and are
#     copied to Worker secrets by .github/workflows/deploy.yml.
#   - Pass the Cloudflare token via CLOUDFLARE_API_TOKEN env only.
#   - Bash + gh + node required. Run from the project root.
#   - gheshlaghi.ir is a legacy exception — this script never touches it.
set -euo pipefail

TEMPLATE_REPO="ardijon/insurance-recruit-template"
ORG="tavana-clients"
SLUG=""
DOMAIN=""
ADMIN_PASSWORD="${TAVANA_ADMIN_PASSWORD:-}"
HOSTING="cloudflare"
WORKERS_DEV_ONLY=0
CF_TOKEN="${CLOUDFLARE_API_TOKEN:-}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --slug) SLUG="$2"; shift 2 ;;
    --domain) DOMAIN="$2"; shift 2 ;;
    --admin-password|--cf-token)
      echo "ERROR: $1 is no longer accepted (secrets must not appear in shell history or the process list). Use TAVANA_ADMIN_PASSWORD / CLOUDFLARE_API_TOKEN env, or the hidden prompt." >&2; exit 1 ;;
    --hosting) HOSTING="$2"; shift 2 ;;
    --org) ORG="$2"; shift 2 ;;
    --workers-dev-only) WORKERS_DEV_ONLY=1; shift ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done

[[ -z "$SLUG" ]] && { echo "ERROR: --slug is required (e.g. buyer-ahmadi)." >&2; exit 1; }
if [[ "$WORKERS_DEV_ONLY" -eq 1 ]]; then
  [[ -n "$DOMAIN" ]] && { echo "ERROR: --workers-dev-only and --domain cannot be combined. Pick one." >&2; exit 1; }
else
  [[ -z "$DOMAIN" ]] && { echo "ERROR: --domain is required (e.g. ahmadi.ir), or use --workers-dev-only." >&2; exit 1; }
fi
if [[ -z "$ADMIN_PASSWORD" ]]; then
  if [[ -t 0 ]]; then
    read -r -s -p "Admin password for the buyer site: " ADMIN_PASSWORD; echo
  else
    echo "ERROR: set TAVANA_ADMIN_PASSWORD (or run interactively for a hidden prompt)." >&2; exit 1
  fi
fi
(( ${#ADMIN_PASSWORD} < 8 )) && { echo "ERROR: admin password must be >= 8 chars." >&2; exit 1; }
case "$HOSTING" in
  cloudflare|vercel|vps|shared) ;;
  *) echo "ERROR: --hosting must be cloudflare|vercel|vps|shared." >&2; exit 1 ;;
esac
[[ "$WORKERS_DEV_ONLY" -eq 1 && "$HOSTING" != "cloudflare" ]] && { echo "ERROR: --workers-dev-only is Cloudflare-only." >&2; exit 1; }
[[ "$DOMAIN" == "gheshlaghi.ir" || "$DOMAIN" == "www.gheshlaghi.ir" ]] && { echo "ERROR: gheshlaghi.ir is a legacy exception — refusing to provision." >&2; exit 1; }

REPO="$ORG/$SLUG"
echo "==> 1/5 creating repo $REPO from template…"
gh repo create "$REPO" --template "$TEMPLATE_REPO" --private 2>&1 | tail -2
gh api "repos/$REPO/topics" -X PUT -f 'names[]=tavana-client' --silent
echo "    topic tavana-client added"

echo "==> 2/5 setting repo secrets…"
printf %s "$ADMIN_PASSWORD" | gh secret set ADMIN_PASSWORD -R "$REPO" >/dev/null
SESSION_SECRET="$(node -e "console.log(require('crypto').randomBytes(32).toString('hex'))")"
printf %s "$SESSION_SECRET" | gh secret set SESSION_SECRET -R "$REPO" >/dev/null
echo "    ADMIN_PASSWORD + SESSION_SECRET set"
if [[ "$HOSTING" == "cloudflare" ]]; then
  if [[ -n "$CF_TOKEN" ]]; then
    export CLOUDFLARE_API_TOKEN="$CF_TOKEN"
    ACCOUNT_ID="$(node ./node_modules/wrangler/bin/wrangler.js whoami 2>/dev/null | grep -a -oE '[0-9a-f]{32}' | head -1 || true)"
    if [[ -n "$ACCOUNT_ID" ]]; then
      printf %s "$CF_TOKEN" | gh secret set CLOUDFLARE_API_TOKEN -R "$REPO" >/dev/null
      printf %s "$ACCOUNT_ID" | gh secret set CLOUDFLARE_ACCOUNT_ID -R "$REPO" >/dev/null
      echo "    CLOUDFLARE_API_TOKEN + CLOUDFLARE_ACCOUNT_ID set"
    else
      echo "    WARN: CF token invalid — skipping CLOUDFLARE_* secrets (set them manually later)."
    fi
  else
    echo "    TODO: set CLOUDFLARE_API_TOKEN + CLOUDFLARE_ACCOUNT_ID on $REPO (CLOUDFLARE_API_TOKEN env was not given)."
  fi
fi

echo "==> 3/5 provisioning data layer…"
DB_NAME="manager_$(echo "$SLUG" | tr '-' '_')_db"
DB_ID=""
if [[ -n "$CF_TOKEN" && "$HOSTING" == "cloudflare" ]]; then
  export CLOUDFLARE_API_TOKEN="$CF_TOKEN"
  W="node ./node_modules/wrangler/bin/wrangler.js"
  DB_ID="$($W d1 list 2>/dev/null | grep -a -E "\| $DB_NAME " | grep -a -oE '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' | head -1 || true)"
  if [[ -z "$DB_ID" ]]; then
    DB_ID="$($W d1 create "$DB_NAME" 2>&1 | grep -a -oE '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' | head -1 || true)"
  fi
  [[ -n "$DB_ID" ]] && echo "    D1 $DB_NAME ($DB_ID)" || echo "    TODO: create D1 '$DB_NAME' manually and fill database_id below."
else
  echo "    TODO: create D1 database '$DB_NAME' (needs CF token) and fill database_id below."
fi
DB_ID="${DB_ID:-00000000-0000-0000-0000-000000000000}"

echo "==> 4/5 generating buyer wrangler.toml…"
APP_VERSION="$(node -p "require('./package.json').version")"
WORKER="manager-${SLUG}"
TMPDIR_WORK="$(mktemp -d)"
gh repo clone "$REPO" "$TMPDIR_WORK/$SLUG" -- --quiet 2>/dev/null
cd "$TMPDIR_WORK/$SLUG"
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
cat > wrangler.toml <<EOF
# Auto-generated by scripts/provision-client.sh for ${DOMAIN:-$SLUG (workers.dev only)} — buyer repo config.
name = "$WORKER"
main = ".open-next/worker.js"
compatibility_date = "2025-08-16"
compatibility_flags = ["nodejs_compat"]
workers_dev = true

[assets]
directory = ".open-next/assets"
binding = "ASSETS"

[vars]
APP_ENV = "production"
DEMO_MODE = "false"
APP_VERSION = "$APP_VERSION"
UPDATE_CHANGELOG_URL = "https://raw.githubusercontent.com/tavana-clients/releases/main/releases.json"

[[d1_databases]]
binding = "DB"
database_name = "$DB_NAME"
database_id = "$DB_ID"

$ROUTES_BLOCK
[build]
command = "npx @opennextjs/cloudflare build"
EOF
# Fail closed: no secret value (or secret name) may reach the buyer repo.
for secret_value in "$ADMIN_PASSWORD" "$SESSION_SECRET" "$CF_TOKEN"; do
  if [[ -n "$secret_value" ]] && grep -qF -- "$secret_value" wrangler.toml; then
    echo "ERROR: generated wrangler.toml contains a secret value — refusing to commit." >&2; exit 1
  fi
done
if grep -qE '^(ADMIN_PASSWORD|SESSION_SECRET)[[:space:]]*=' wrangler.toml; then
  echo "ERROR: generated wrangler.toml declares a secret var — refusing to commit." >&2; exit 1
fi
git add wrangler.toml
git -c user.name="provision-bot" -c user.email="bot@users.noreply.github.com" commit -m "provision: buyer config for $DOMAIN" --quiet
git push origin HEAD --quiet
cd - >/dev/null
rm -rf "$TMPDIR_WORK"
echo "    wrangler.toml committed to $REPO"

echo "==> 5/5 triggering initial deploy…"
if [[ "$HOSTING" == "cloudflare" && -n "$CF_TOKEN" ]]; then
  echo "    push to main already triggers .github/workflows/deploy.yml (auto-deploy on push)."
else
  gh workflow run deploy.yml -R "$REPO" 2>/dev/null \
    && echo "    workflow_dispatch sent (deploy.yml)" \
    || echo "    TODO: trigger deploy manually (push to main or run deploy.yml)."
fi

echo ""
echo "================ PROVISION SUMMARY ================"
echo "Repo:      https://github.com/$REPO"
if [[ "$WORKERS_DEV_ONLY" -eq 1 ]]; then
  echo "Site:      https://$WORKER.<account>.workers.dev  (workers.dev only; exact URL in deploy log / Cloudflare dashboard)"
  echo "Admin:     https://$WORKER.<account>.workers.dev/admin"
  echo "Later:     attach a domain by adding routes to the buyer wrangler.toml (same DB/secrets)."
else
  echo "Site:      https://$DOMAIN  (add CNAME $DOMAIN -> workers.dev, or move nameservers; DNS may take hours)"
  echo "Admin:     https://$DOMAIN/admin"
fi
echo "Worker:    $WORKER"
echo "D1:        $DB_NAME ($DB_ID)"
case "$HOSTING" in
  cloudflare)
    if [[ "$WORKERS_DEV_ONLY" -eq 1 ]]; then
      echo "TODO: verify CLOUDFLARE_* secrets on $REPO; attach a domain later when ready."
    else
      echo "TODO: add domain to CF zone + verify CLOUDFLARE_* secrets on $REPO."
    fi ;;
  vercel)  echo "TODO (vercel): import $REPO in Vercel dashboard, set ADMIN_PASSWORD/SESSION_SECRET env, add domain $DOMAIN." ;;
  vps)     echo "TODO (vps): on server: git clone $REPO, run scripts/update.sh, point nginx to it, add TLS for $DOMAIN." ;;
  shared)  echo "TODO (shared): npm run build, upload .next + public via FTP/cPanel, set env, bind $DOMAIN." ;;
esac
echo "خلاصه فارسی: ریپوی $SLUG ساخته و پیکربندی شد؛ دیپلوی اولیه آغاز شد. موارد TODO بالا را انجام دهید."
echo "=================================================="
