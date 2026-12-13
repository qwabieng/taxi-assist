-- Hardening checks for docs/release/production-readiness-checklist.md items 2-12.
-- Runs in one transaction and rolls back: safe against staging.
--   supabase test db --linked supabase/tests
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;

select plan(35);

-- ---------------------------------------------------------------------------
-- Fixtures (all rolled back)
-- ---------------------------------------------------------------------------
insert into auth.users (id, email, aud, role, raw_user_meta_data)
values
  ('00000000-0000-4000-a000-000000000001', 'rider.test@tripapp.invalid', 'authenticated', 'authenticated', '{"profile_type":"RIDER"}'),
  ('00000000-0000-4000-a000-000000000002', 'owner.test@tripapp.invalid', 'authenticated', 'authenticated', '{"profile_type":"RIDER"}'),
  ('00000000-0000-4000-a000-000000000003', 'other.test@tripapp.invalid', 'authenticated', 'authenticated', '{"profile_type":"RIDER"}');

update public.profiles
set profile_type = 'RIDER', status = 'APPROVED', cellphone = '0820000001', selfie_url = 'selfies/test.jpg'
where id in ('00000000-0000-4000-a000-000000000001', '00000000-0000-4000-a000-000000000003');

insert into public.wallets (profile_id, wallet_type, balance)
values ('00000000-0000-4000-a000-000000000001', 'RIDER', 1000)
on conflict (profile_id, wallet_type) do update set balance = 1000;

insert into public.media_partners (id, name, status)
values ('00000000-0000-4000-b000-000000000001', 'Test Partner', 'active');

insert into public.partner_members (partner_id, user_id, role, joined_at)
values ('00000000-0000-4000-b000-000000000001', '00000000-0000-4000-a000-000000000002', 'owner', now());

insert into public.ad_campaigns (campaign_id, advertiser, video_path, status, partner_id, package_id, impressions_purchased, payment_status)
select '00000000-0000-4000-c000-000000000001', 'Paid draft', 'pending://upload', 'DRAFT',
       '00000000-0000-4000-b000-000000000001', id, coalesce(min_impressions, 1000), 'pending'
from public.ad_packages where slug = 'basic';

insert into public.ad_campaigns (campaign_id, advertiser, video_path, status, partner_id, package_id, impressions_purchased, payment_status)
select '00000000-0000-4000-c000-000000000002', 'Trial draft', 'pending://upload', 'DRAFT',
       '00000000-0000-4000-b000-000000000001', id, 0, 'pending'
from public.ad_packages where slug = 'basic';

create temporary table t_ids (k text primary key, v text) on commit drop;
grant all on t_ids to authenticated;

-- Helper: act as a signed-in user.
create or replace function pg_temp.act_as(p_uid uuid) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claims', json_build_object('sub', p_uid, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', p_uid::text, true);
  execute 'set local role authenticated';
end;
$$;

-- ---------------------------------------------------------------------------
-- Trial provisioning (service side)
-- ---------------------------------------------------------------------------
select is(
  (public.provision_partner_trial('00000000-0000-4000-b000-000000000001')->>'ok')::boolean, true,
  'provision_partner_trial grants the trial');
select is(
  (public.provision_partner_trial('00000000-0000-4000-b000-000000000001')->>'already_provisioned')::boolean, true,
  'provision_partner_trial is idempotent');
select ok(
  (select promotional_credits_balance > 0 and trial_ends_at > now() from public.media_partners where id = '00000000-0000-4000-b000-000000000001'),
  'welcome credits and trial window come from package defaults');
select is(
  (select count(*)::int from public.partner_credit_ledger where partner_id = '00000000-0000-4000-b000-000000000001' and reason = 'welcome_credits'),
  1, 'exactly one welcome credit ledger row');

-- ---------------------------------------------------------------------------
-- Partner owner: direct writes are blocked, RPCs work
-- ---------------------------------------------------------------------------
select pg_temp.act_as('00000000-0000-4000-a000-000000000002');

select throws_ok(
  $$update public.ad_campaigns set payment_status = 'paid' where campaign_id = '00000000-0000-4000-c000-000000000001'$$,
  '42501', null, 'partner cannot mark a campaign paid directly');
select throws_ok(
  $$update public.ad_campaigns set status = 'ACTIVE' where campaign_id = '00000000-0000-4000-c000-000000000001'$$,
  '42501', null, 'partner cannot activate a campaign directly');
select throws_ok(
  $$insert into public.ad_campaigns (advertiser, video_path, status, partner_id, payment_status)
    values ('x', 'x', 'ACTIVE', '00000000-0000-4000-b000-000000000001', 'paid')$$,
  '42501', null, 'partner cannot insert campaigns directly');
select throws_ok(
  $$update public.media_partners set promotional_credits_balance = 999999 where id = '00000000-0000-4000-b000-000000000001'$$,
  '42501', null, 'partner cannot edit their own credits');
select throws_ok(
  $$update public.media_partners set trial_ends_at = now() + interval '1 year' where id = '00000000-0000-4000-b000-000000000001'$$,
  '42501', null, 'partner cannot extend their own trial');
select lives_ok(
  $$update public.ad_campaigns set advertiser = 'Renamed' where campaign_id = '00000000-0000-4000-c000-000000000001'$$,
  'partner can still edit creative copy fields');
select throws_ok(
  $$select public.partner_confirm_campaign_payment('00000000-0000-4000-c000-000000000001', gen_random_uuid(), 'x', 1, 'COMPLETE')$$,
  '42501', null, 'partner cannot call the payment confirmation RPC');
select throws_ok(
  $$select public.expire_approved_documents()$$,
  '42501', null, 'expire_approved_documents is not callable by signed-in users');

-- Prepare payment twice: same pending row is reused.
insert into t_ids values ('pay1', public.partner_prepare_campaign_payment('00000000-0000-4000-c000-000000000001', '00000000-0000-4000-b000-000000000001')->>'payment_id');
insert into t_ids values ('pay1b', public.partner_prepare_campaign_payment('00000000-0000-4000-c000-000000000001', '00000000-0000-4000-b000-000000000001')->>'payment_id');
select is((select v from t_ids where k = 'pay1b'), (select v from t_ids where k = 'pay1'), 'repeat checkout reuses the open payment');

-- Trial claim
select is(
  (public.partner_trial_status('00000000-0000-4000-b000-000000000001')->>'eligible')::boolean, true,
  'new partner is trial eligible');
select is(
  public.partner_claim_trial_campaign('00000000-0000-4000-c000-000000000002', '00000000-0000-4000-b000-000000000001')->>'ok', 'true',
  'partner claims the trial on a draft');
select is(
  public.partner_claim_trial_campaign('00000000-0000-4000-c000-000000000001', '00000000-0000-4000-b000-000000000001')->>'error', 'already_claimed',
  'trial can only be claimed once');
select lives_ok(
  $$update public.ad_campaigns set status = 'PENDING_REVIEW' where campaign_id = '00000000-0000-4000-c000-000000000002' and false$$,
  'no-op update passes the guard');

-- Other signed-in user cannot act for the partner.
select pg_temp.act_as('00000000-0000-4000-a000-000000000003');
select is(
  public.partner_request_campaign_cancellation('00000000-0000-4000-c000-000000000001', '00000000-0000-4000-b000-000000000001', 'test')->>'error', 'not_authorized',
  'non-member cannot request cancellation');
select is(
  public.partner_claim_trial_campaign('00000000-0000-4000-c000-000000000001', '00000000-0000-4000-b000-000000000001')->>'error', 'not_authorized',
  'non-member cannot claim a trial');

reset role;

select is(
  (select payment_status || '/' || is_trial::text from public.ad_campaigns where campaign_id = '00000000-0000-4000-c000-000000000002'),
  'trial/true', 'trial campaign is funded as trial');
select is(
  (select promotional_credits_balance from public.media_partners where id = '00000000-0000-4000-b000-000000000001'),
  0, 'trial claim consumed the welcome credits');

-- ---------------------------------------------------------------------------
-- Payment confirmation (service side, as the webhook would)
-- ---------------------------------------------------------------------------
select is(
  public.partner_confirm_campaign_payment('00000000-0000-4000-c000-000000000001', (select v from t_ids where k = 'pay1')::uuid, 'pf-1', 1, 'COMPLETE')->>'error',
  'amount_mismatch', 'underpayment is rejected');
select is(
  (select payment_status from public.ad_campaigns where campaign_id = '00000000-0000-4000-c000-000000000001'),
  'pending', 'campaign stays unpaid after a mismatched amount');

insert into t_ids values ('pay2', (
  select id::text from public.campaign_payments where campaign_id = '00000000-0000-4000-c000-000000000001' and status = 'pending' limit 1));
select is(
  (select v from t_ids where k = 'pay2'), null, 'mismatched payment is no longer pending');

select pg_temp.act_as('00000000-0000-4000-a000-000000000002');
delete from t_ids where k = 'pay2';
insert into t_ids values ('pay2', public.partner_prepare_campaign_payment('00000000-0000-4000-c000-000000000001', '00000000-0000-4000-b000-000000000001')->>'payment_id');
reset role;

select is(
  public.partner_confirm_campaign_payment('00000000-0000-4000-c000-000000000001', (select v from t_ids where k = 'pay2')::uuid, 'pf-2',
    (select amount_cents from public.campaign_payments where id = (select v from t_ids where k = 'pay2')::uuid), 'COMPLETE')->>'ok',
  'true', 'exact amount confirms the payment');
select is(
  public.partner_confirm_campaign_payment('00000000-0000-4000-c000-000000000001', (select v from t_ids where k = 'pay2')::uuid, 'pf-2',
    (select amount_cents from public.campaign_payments where id = (select v from t_ids where k = 'pay2')::uuid), 'COMPLETE')->>'already_confirmed',
  'true', 'duplicate notification is idempotent');

select pg_temp.act_as('00000000-0000-4000-a000-000000000002');
select is(
  public.partner_prepare_campaign_payment('00000000-0000-4000-c000-000000000001', '00000000-0000-4000-b000-000000000001')->>'error',
  'already_funded', 'a paid campaign cannot be paid again');
reset role;

-- ---------------------------------------------------------------------------
-- Rider wallet: server fare, single debit, refund on cancel
-- ---------------------------------------------------------------------------
select pg_temp.act_as('00000000-0000-4000-a000-000000000001');
-- ~2.2 km apart in Sandton; client claims R1.
insert into t_ids values ('trip1', public.rider_request_trip(-26.1076, 28.0567, -26.0880, 28.0560, 'A', 'B', 'WALLET', 1, 300)->'trip'->>'trip_id');
reset role;

select ok(
  (select estimated_fare between 35 and 60 from public.trips where trip_id = (select v from t_ids where k = 'trip1')::uuid),
  'estimated fare is computed by the server, not the client');
select is(
  (select balance from public.wallets where profile_id = '00000000-0000-4000-a000-000000000001' and wallet_type = 'RIDER'),
  1000 - (select estimated_fare from public.trips where trip_id = (select v from t_ids where k = 'trip1')::uuid),
  'wallet is debited the server fare when the trip is created');

select pg_temp.act_as('00000000-0000-4000-a000-000000000001');
select is(
  public.rider_debit_wallet_for_trip((select v from t_ids where k = 'trip1')::uuid, 999)->>'already_debited', 'true',
  'legacy debit RPC does not charge twice');
select is(
  public.record_ad_view_event((select v from t_ids where k = 'trip1')::uuid, '00000000-0000-4000-a000-000000000003',
    '00000000-0000-4000-c000-000000000001', 'STARTED')->>'error', 'trip_not_in_progress',
  'ad views need an in-progress trip');
select lives_ok(
  format($$select public.rider_cancel_trip(%L, 'test')$$, (select v from t_ids where k = 'trip1')),
  'rider cancels the trip');
reset role;

select is(
  (select balance from public.wallets where profile_id = '00000000-0000-4000-a000-000000000001' and wallet_type = 'RIDER'),
  1000::numeric, 'cancelled wallet trip is refunded in full');

select pg_temp.act_as('00000000-0000-4000-a000-000000000003');
select is(
  public.get_next_ads_for_trip((select v from t_ids where k = 'trip1')::uuid)->>'error', 'not_your_trip',
  'another rider cannot pull ads for this trip');
reset role;

update public.wallets set balance = 0 where profile_id = '00000000-0000-4000-a000-000000000001' and wallet_type = 'RIDER';
select pg_temp.act_as('00000000-0000-4000-a000-000000000001');
select throws_ok(
  $$select public.rider_request_trip(-26.1076, 28.0567, -26.0880, 28.0560, 'A', 'B', 'WALLET', 1, 300)$$,
  'P0001', 'Insufficient wallet balance', 'wallet trip with no balance is refused');
reset role;

select * from finish();
rollback;
