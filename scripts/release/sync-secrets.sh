#!/usr/bin/env bash
# Push TripApp runtime secrets for ONE environment to Supabase (Edge Function secrets)
# and Vercel (staging -> Preview, production -> Production). Values are never printed.
#
#   scripts/release/sync-secrets.sh <staging|production> <secrets-file>
#
# <secrets-file> is a KEY=VALUE file you keep OUTSIDE the repo, e.g.
# ~/.config/tripapp/production.secrets (template: scripts/release/secrets.example).
# Missing keys are skipped. Run it from a logged-in machine (supabase login, vercel login).
set -euo pipefail

ENV="${1:?staging|production}"; FILE="${2:?secrets file}"
case "$ENV" in
  staging)    REF=twemeqotfdbgfbrrztcd; VERCEL_ENV=preview ;;
  production) REF=uizzvjborqiclmuzadgq; VERCEL_ENV=production ;;
  *) echo "env must be staging or production" >&2; exit 2 ;;
esac
[[ -f "$FILE" ]] || { echo "no such file: $FILE" >&2; exit 2; }
case "$(cd "$(dirname "$FILE")" && pwd)" in "$(cd "$(dirname "$0")/../.." && pwd)"*)
  echo "keep the secrets file outside the repository" >&2; exit 2 ;; esac

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
declare -A S=()
while IFS= read -r line || [[ -n "$line" ]]; do
  [[ -z "$line" || "$line" == \#* || "$line" != *=* ]] && continue
  S["${line%%=*}"]="${line#*=}"
done < "$FILE"

# PayFast must match the environment: sandbox for staging, live for production.
if [[ -n "${S[PAYFAST_CHECKOUT_URL]:-}" ]]; then
  if [[ "$ENV" == production && "${S[PAYFAST_CHECKOUT_URL]}" == *sandbox* ]]; then
    echo "production PAYFAST_CHECKOUT_URL points at the sandbox" >&2; exit 2; fi
  if [[ "$ENV" == staging && "${S[PAYFAST_CHECKOUT_URL]}" != *sandbox* ]]; then
    echo "staging PAYFAST_CHECKOUT_URL must be the PayFast sandbox" >&2; exit 2; fi
fi
if [[ "$ENV" == production && -n "${S[PAYFAST_SKIP_ITN_VALIDATION]:-}" ]]; then
  echo "PAYFAST_SKIP_ITN_VALIDATION is not allowed in production" >&2; exit 2; fi

FUNCTION_KEYS=(PAYFAST_MERCHANT_ID PAYFAST_MERCHANT_KEY PAYFAST_PASSPHRASE PAYFAST_CHECKOUT_URL
  RESEND_API_KEY EMAIL_INTERNAL_SECRET EMAIL_FROM EMAIL_SUPPORT_EMAIL EMAIL_BRAND_NAME
  EMAIL_PROVIDER_ORDER NEXT_PUBLIC_SITE_URL DRIVER_APP_RETURN_URL)
declare -A VERCEL_KEYS=(
  [trip_media_web]="PAYFAST_MERCHANT_ID PAYFAST_MERCHANT_KEY PAYFAST_PASSPHRASE PAYFAST_CHECKOUT_URL EMAIL_INTERNAL_SECRET"
  [trip_website]="EMAIL_INTERNAL_SECRET"
  [admin_app]="EMAIL_INTERNAL_SECRET"
)

# 1. Supabase Edge Function secrets
TMP="$(mktemp)"; trap 'rm -f "$TMP"' EXIT; chmod 600 "$TMP"
n=0
for k in "${FUNCTION_KEYS[@]}"; do
  [[ -n "${S[$k]:-}" ]] && { printf '%s=%s\n' "$k" "${S[$k]}" >> "$TMP"; n=$((n+1)); }
done
if (( n > 0 )); then
  supabase secrets set --project-ref "$REF" --env-file "$TMP" >/dev/null
  echo "supabase $REF: set $n function secrets"
fi

# 2. Vercel (Sensitive variables; update if present, otherwise add)
for app in "${!VERCEL_KEYS[@]}"; do
  P="$ROOT/apps/$app/.vercel/project.json"
  [[ -f "$P" ]] || { echo "skip $app: not linked (cd apps/$app && vercel link)"; continue; }
  for k in ${VERCEL_KEYS[$app]}; do
    [[ -n "${S[$k]:-}" ]] || continue
    if printf %s "${S[$k]}" | (cd "$ROOT/apps/$app" && vercel env update "$k" --environment "$VERCEL_ENV" --sensitive --yes) >/dev/null 2>&1 \
      || printf %s "${S[$k]}" | (cd "$ROOT/apps/$app" && vercel env add "$k" "$VERCEL_ENV" --sensitive --yes) >/dev/null 2>&1; then
      echo "vercel $app ($VERCEL_ENV): $k"
    else
      echo "vercel $app ($VERCEL_ENV): FAILED $k" >&2
    fi
  done
done
echo "Done. Redeploy the web apps for Vercel changes to take effect."
