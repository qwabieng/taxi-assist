# TripApp production readiness report

Date: 2026-12-13. Branch: `release/production-readiness` (not pushed). Item-level detail: [production-readiness-checklist.md](production-readiness-checklist.md).

Only results that were run and observed are reported as done. Anything not executed is marked as such.

## 1. Summary

| Area | State |
|---|---|
| Security and money fixes (P0) | Fixed; database behaviour verified on staging by a 35-test pgTAP suite |
| Broken journeys (P1): trial, ad delivery, fares | Fixed; database side verified on staging |
| Staging / production isolation | Done for mobile (flavors + startup guard) and web (Vercel Preview vs Production) |
| Production database | All 41 migrations and 6 edge functions applied |
| Web apps | Website, admin and partner apps live on production domains against the production project |
| Download centre | Live; staging builds downloadable on the protected preview; production waits on signed builds |
| Android | Staging APKs built, verified and published; production blocked on a signing key |
| CI | All jobs green on PR #1 (web, Flutter, fresh-database migrate + pgTAP 35/35, release hygiene) |
| Secrets | Service role keys set in Vercel; PayFast and email secrets need the owner |

## 2. Issues found and fixed

P0/P1 items 1–13 are listed in the checklist. Found during this pass:

- **Non-members passed partner authorization.** `trip_private.partner_role()` returned NULL for non-members, and `if partner_role(p) not in (...)` treats NULL as "not denied". Nine partner RPCs (payments, subscription, trial claim, cancellation) were affected. Fixed by returning `'none'` (`20261213090000_partner_role_never_null.sql`); found and verified by pgTAP.
- **A migration could not apply on a fresh database.** `20260507160000` nested `$$` quoting; production stopped there. Fixed with `$do$` quoting, behaviour unchanged.

## 3. Testing

| Check | Result |
|---|---|
| pgTAP `payments_trial_ads_hardening.test.sql` on staging (rolled back) | 35/35 pass (33/35 before the partner role fix) |
| Rider app `flutter analyze` / `flutter test` | clean / 22 pass |
| Driver app `flutter analyze` / `flutter test` | clean / 10 pass |
| Admin, partner, website `tsc` + `eslint` | 0 errors |
| Vercel builds (preview and production, all three apps) | Ready |
| Download flow on staging preview | 302 to signed URL, downloaded APK SHA-256 matches manifest; unknown app/ABI 404; anonymous visitors sent to Vercel SSO |
| Production smoke | tripapp.co.za, /download, admin./login, media./login all 200 |
| CI on PR #1 | all jobs pass; fresh database applies all migrations; pgTAP 35/35 |
| Not run | pgTAP on production; end-to-end PayFast sandbox payment; on-device install of the staging APKs |

## 4. Environments

| | Staging | Production |
|---|---|---|
| Supabase | `twemeqotfdbgfbrrztcd` | `uizzvjborqiclmuzadgq` |
| Web (Vercel) | `staging` branch: staging.tripapp.co.za, admin.staging.tripapp.co.za, media.staging.tripapp.co.za (Vercel login required) | `main` branch: tripapp.co.za, admin.tripapp.co.za, media.tripapp.co.za |
| Android app ids | `co.taxassist.taxi_assist_rider.staging`, `co.taxassist.driver.staging` | `co.taxassist.taxi_assist_rider`, `co.taxassist.driver` |
| Mobile config | `apps/<app>/env/staging.env` (gitignored) | `apps/<app>/env/production.env` (gitignored) |

Mobile apps refuse to start when the compiled environment and the bundled Supabase project disagree; development builds refuse the production project. Only anon keys are bundled; the build script checks the key's claims.

## Release flow

Merge to `staging` → staging sites redeploy against the staging database. Merge `staging` (or a PR) to `main` → production sites redeploy against production. Pull requests get throwaway preview URLs, also on staging data.

## 5. Android builds

| App | Env | Version | Files (per ABI) | Published |
|---|---|---|---|---|
| Rider | staging | 0.1.1 (2) | arm64-v8a 22.7 MB, armeabi-v7a 19.9 MB | staging `app-downloads` |
| Driver | staging | 0.1.0 (1) | arm64-v8a 29.0 MB, armeabi-v7a 26.2 MB | staging `app-downloads` |
| Both | production | — | blocked: no signing key | — |

APKs are split per ABI because the Supabase project limits uploads to 50 MB (the universal rider APK was 61 MB). Storage layout: `app-downloads/{rider|driver}/android/releases/{version}/` plus `manifest.json`; the bucket is private and the website hands out 10-minute signed URLs.

## 6. Owner actions

1. **Signing key: done.** Upload keystore (alias `upload`, RSA 4096, valid ~27 years) is in `~/.config/tripapp/android/` on the release Mac with its `key.properties`, and in the `production` GitHub environment. **Back both files up somewhere safe (e.g. a password manager)**: losing them means you cannot update the apps under the same Play listing without Google's upload-key reset. Certificate SHA-256: `15:B9:07:8D:36:A5:7D:C0:31:4E:37:8A:63:18:20:D0:B6:7E:36:9E:EE:0E:3A:B2:8E:1E:DF:FF:37:B8:5D:03`.
2. **Secrets.** Fill `scripts/release/secrets.example` into `~/.config/tripapp/<env>.secrets` and run `scripts/release/sync-secrets.sh <env> <file>` for staging and production; redeploy the partner app.
3. **First admin.** Production starts empty: create the first admin account.
4. **Optional cleanup.** Remove the unused service role key from the admin project: `cd apps/admin_app && vercel env rm SUPABASE_SERVICE_ROLE_KEY production --confirm-name SUPABASE_SERVICE_ROLE_KEY` (and `preview`).
5. **Review and merge** PR #1.

## 7. Release scripts

| Script | Purpose |
|---|---|
| GitHub Actions **Android release** (`gh workflow run android-release.yml -f app=both -f environment=staging -f notes="..."`) | Builds on GitHub and publishes to that environment's download centre; the usual way to release |
| `scripts/release/build-android.sh <app> <env> [apk\|aab\|both]` | Flavored build with the right config, per-ABI APKs, SHA-256 |
| `scripts/release/publish_android.py <app> <env>` | Upload to `app-downloads`, update manifest; never overwrites without `--force` |
| `scripts/release/deploy-web.sh <app> <preview\|production>` | Vercel deploy from the repo root |
| `scripts/release/sync-secrets.sh <env> <file>` | Push PayFast/email secrets to Supabase and Vercel |
