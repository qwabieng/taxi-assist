#!/usr/bin/env bash
# Build a TripApp Android release for one app and one environment.
#
#   scripts/release/build-android.sh <rider|driver> <staging|production> [apk|aab|both]
#
# - Bundles apps/<app>_app/env/<env>.env as assets/default.env (restored afterwards).
# - Builds with --flavor <env> --dart-define=APP_ENV=<env>; the app refuses to start if
#   the bundled Supabase URL is not the project for that environment.
# - Production needs android/key.properties (Gradle refuses debug-signed production builds).
# - APKs are split per ABI (arm64-v8a, armeabi-v7a); the AAB is universal (Play splits it).
# - Copies outputs to dist/android/<app>/<env>/<version>/ with a SHA-256 next to each file.
set -euo pipefail

APP="${1:?rider|driver}"; ENV="${2:?staging|production}"; KIND="${3:-both}"
case "$APP" in rider|driver) ;; *) echo "app must be rider or driver" >&2; exit 2;; esac
case "$ENV" in staging|production) ;; *) echo "env must be staging or production" >&2; exit 2;; esac

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
DIR="$ROOT/apps/${APP}_app"
ENV_FILE="$DIR/env/$ENV.env"
[[ -f "$ENV_FILE" ]] || { echo "missing $ENV_FILE (copy env/example.env.example)" >&2; exit 2; }

declare -A REF=([staging]=twemeqotfdbgfbrrztcd [production]=uizzvjborqiclmuzadgq)
grep -q "^SUPABASE_URL=https://${REF[$ENV]}.supabase.co" "$ENV_FILE" \
  || { echo "$ENV_FILE does not point at the $ENV project" >&2; exit 2; }
grep -q "^APP_ENV=$ENV$" "$ENV_FILE" || { echo "$ENV_FILE must set APP_ENV=$ENV" >&2; exit 2; }
# The bundled key must be the public anon key of this environment's project (never service_role).
python3 - "$ENV_FILE" "${REF[$ENV]}" <<'PY' || exit 2
import base64, json, sys
env = dict(l.split("=", 1) for l in open(sys.argv[1]).read().splitlines() if "=" in l and not l.startswith("#"))
key = env.get("SUPABASE_ANON_KEY", "")
try:
    claims = json.loads(base64.urlsafe_b64decode(key.split(".")[1] + "=="))
except Exception:
    sys.exit("SUPABASE_ANON_KEY is not a Supabase JWT")
if claims.get("role") != "anon" or claims.get("ref") != sys.argv[2]:
    sys.exit(f"SUPABASE_ANON_KEY must be the anon key of {sys.argv[2]} (got role={claims.get('role')}, ref={claims.get('ref')})")
PY

BACKUP="$(mktemp)"; [[ -f "$DIR/assets/default.env" ]] && cp "$DIR/assets/default.env" "$BACKUP"
restore() { [[ -s "$BACKUP" ]] && cp "$BACKUP" "$DIR/assets/default.env"; rm -f "$BACKUP"; }
trap restore EXIT
cp "$ENV_FILE" "$DIR/assets/default.env"

VERSION="$(grep -E '^version:' "$DIR/pubspec.yaml" | awk '{print $2}')"   # e.g. 0.1.1+2
OUT="$ROOT/dist/android/$APP/$ENV/${VERSION%%+*}"
mkdir -p "$OUT"
ARGS=(--release --flavor "$ENV" --dart-define=APP_ENV="$ENV")

cd "$DIR"
if [[ "$KIND" == apk || "$KIND" == both ]]; then
  # One APK per ABI keeps each file small (Supabase Storage caps object size per project).
  flutter build apk "${ARGS[@]}" --split-per-abi --target-platform android-arm,android-arm64
  for ABI in arm64-v8a armeabi-v7a; do
    cp "build/app/outputs/flutter-apk/app-$ABI-$ENV-release.apk" "$OUT/trip-$APP-$ENV-$VERSION-$ABI.apk"
  done
fi
if [[ "$KIND" == aab || "$KIND" == both ]]; then
  flutter build appbundle "${ARGS[@]}"
  cp "build/app/outputs/bundle/${ENV}Release/app-$ENV-release.aab" "$OUT/trip-$APP-$ENV-$VERSION.aab"
fi
( cd "$OUT" && for f in *.apk *.aab; do [[ -f "$f" ]] && shasum -a 256 "$f" > "$f.sha256"; done; true )
echo "Built into $OUT:"; ls -l "$OUT"
