# Production readiness checklist

Audit date: 2026-12-12. Branch: `release/production-readiness`.

Verification (2026-12-13): the 35-test pgTAP suite `supabase/tests/payments_trial_ads_hardening.test.sql` passes on staging, covering the database side of items 2–7, 9–12 and the partner role fix below. App-side changes are covered by tsc/eslint and Flutter analyze/test. Items stay `[~]` until exercised end-to-end with real PayFast sandbox payments and a device.

Status key: `[x]` fixed and verified, `[~]` fixed in code, verification pending, `[ ]` open, `[!]` blocked on a decision or credential.

## P0: security and money

| # | Issue | Root cause | Fix |
|---|---|---|---|
| 1 | `[~]` Partner can mark a campaign paid from the browser | `lib/billing/process-checkout-return.ts` confirmed payments from return-URL query params and skipped signature checks when no `signature` param was sent | Return page is read-only; only the PayFast ITN webhook confirms payments |
| 2 | `[~]` ITN webhook trusts the posted amount | `partner_confirm_*` RPCs stored `p_amount_cents` without comparing it to the amount quoted at checkout; no PayFast server-side validation; top-up ignored `payment_status` | RPCs reject amount mismatches; webhook validates with PayFast `/eng/query/validate`; top-up takes a status |
| 3 | `[~]` Partner can activate an unpaid, unapproved campaign | `ad_campaigns_update_partner` RLS allows any column change; `resumeCampaign` writes `status = 'ACTIVE'` directly; direct inserts can set `payment_status = 'paid'` | Trigger blocks client-side changes to money and impression columns, allows only valid partner status transitions, and blocks direct inserts |
| 4 | `[~]` Starter subscription payments not idempotent | `partner_prepare_starter_subscription_payment` inserted a new `trialing` subscription per attempt; confirm had no idempotency, campaign match or amount check | Reuse one pending subscription per campaign (`incomplete` status); confirm is idempotent and verified |
| 5 | `[~]` A paid campaign could be paid again | `partner_prepare_campaign_payment` did not check `payment_status` | Rejects already-paid campaigns and reuses an open pending payment |
| 6 | `[~]` Ad impressions and rider rewards can be forged | `record_ad_view_event`, `record_ad_click`, `finalize_trip_ad_rewards` accepted any trip and rider id from any signed-in user | Caller must be the trip's rider; trip state enforced; one view per campaign per trip |
| 7 | `[~]` Rider chooses how much the wallet is charged | `rider_debit_wallet_for_trip` debited a client amount, repeatable, any trip state; fare came from the client; cancellations never refunded | Server computes the fare with the existing rule; wallet debit is atomic with the request and idempotent; cancellation refunds |
| 8 | `[~]` `expire_approved_documents()` callable by anyone | default `PUBLIC` execute | Revoked; service role only |
| 9 | `[~]` Any signed-in user can request cancellation of any campaign | `partner_request_campaign_cancellation` lacked a membership check | Role check added |

## P1: broken journeys

| # | Issue | Root cause | Fix |
|---|---|---|---|
| 10 | `[~]` Free trial does not work | Signup set credits to 0 and created no trial subscription; no way to run a campaign on trial credits | `provision_partner_trial` grants the existing defaults (14 days, 1,000 impression credits from `ad_packages`) once; `partner_claim_trial_campaign` funds one campaign from credits, independent of paid purchases |
| 11 | `[~]` Partner ads never reach riders | `video_path` is a storage path; rider app only plays `http` URLs and fell back to a sample video, then faked 5 watched seconds on error | Rider app signs the storage URL; storage policy lets riders read creatives of deliverable campaigns only; failed playback records `ABANDONED` |
| 12 | `[~]` Ad delivery ignores schedule, payment and approval | `get_next_ads_for_trip` only checked `status = 'ACTIVE'` | Filters start/end date, payment or trial, approved creative, active partner, trial window |
| 13 | `[~]` Wallet trip final fare can differ from what was charged | Driver types the final fare freely | Wallet trips complete at the prepaid fare; cash trips default to the estimate when the driver leaves it blank |

## P2: environments and release

| # | Item | Status |
|---|---|---|
| 14 | Staging (`twemeqotfdbgfbrrztcd`) and production (`uizzvjborqiclmuzadgq`) config per app | `[x]` mobile `env/<env>.env` + startup guard; Vercel Preview = staging, Production = production |
| 15 | Flutter staging/production flavors with distinct application ids | `[x]` staging APK verified: `co.taxassist.taxi_assist_rider.staging`, "Trip Rider (Staging)", staging config only |
| 16 | Production Android signing key | `[x]` upload keystore created (kept outside the repo, in the `production` GitHub environment); production releases build on GitHub |
| 17 | Website download centre backed by a release manifest in Supabase Storage | `[x]` staging: rider/driver builds published, download through preview verified (SHA-256 match); production page live, waiting on signed builds |
| 18 | Vercel preview = staging, production = production env vars and domains | `[x]` all three apps redeployed; tripapp.co.za, admin., media. on production |
| 19 | CI: lint, typecheck, tests, migration validation | `[x]` all CI jobs green on PR #1, including fresh-database migrate + pgTAP 35/35 |
| 20 | Server-only secrets set in each environment (service role, PayFast, email) | `[!]` service role set in Vercel; PayFast and email need the owner to run `scripts/release/sync-secrets.sh` |
| 21 | Production database: all migrations and edge functions | `[x]` 41/41 migrations, 6 functions (webhooks without JWT, as on staging) |
| 22 | `partner_role()` returned NULL for non-members, so `not in (...)` guards let them through (9 RPCs) | `[x]` fixed in `20261213090000`, verified by pgTAP |
| 23 | Migration `20260507160000` could not apply on a fresh database (nested `$$`) | `[x]` fixed; production applied cleanly |

## Known gaps, not fixed in this pass

- Rider reward caps in `trip_media_settings.reward_caps` are stored but not enforced in `finalize_trip_ad_rewards`.
- `NO_SHOW` trips paid by wallet are not refunded automatically; needs a business rule.
- Fare uses straight-line distance (existing rule); Directions API is not wired.
- Paystack remains a placeholder (ADR 003).
- `clerk-webhook` edge function is deployed on staging but not in the repo; not deployed to production.
- Production has no admin user yet; create one before using admin.tripapp.co.za.
- `@clerk/nextjs` is still a dependency of admin and partner apps but unused.
