#!/usr/bin/env bash
# Deploy one web app to Vercel from the repo root (projects use Root Directory = apps/<app>).
#
#   scripts/release/deploy-web.sh <trip_website|admin_app|trip_media_web> <preview|production>
#
# Normally you don't need this: pushes to `staging` deploy staging.tripapp.co.za (+ admin./media.staging)
# and pushes to `main` deploy production. Use it for one-off deploys.
# preview    -> Preview env vars    -> staging Supabase (twemeqotfdbgfbrrztcd), behind Vercel protection
# production -> Production env vars -> production Supabase (uizzvjborqiclmuzadgq), public domains
# Needs apps/<app>/.vercel/project.json (cd apps/<app> && vercel link --project <name>).
set -euo pipefail
APP="${1:?app}"; TARGET="${2:?preview|production}"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
P="$ROOT/apps/$APP/.vercel/project.json"
[[ -f "$P" ]] || { echo "apps/$APP is not linked to a Vercel project" >&2; exit 2; }
read -r PROJECT ORG < <(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["projectId"], d["orgId"])' "$P")
ARGS=(deploy --yes)
case "$TARGET" in preview) ;; production) ARGS+=(--prod) ;; *) echo "target must be preview or production" >&2; exit 2 ;; esac
cd "$ROOT"
VERCEL_PROJECT_ID="$PROJECT" VERCEL_ORG_ID="$ORG" vercel "${ARGS[@]}"
