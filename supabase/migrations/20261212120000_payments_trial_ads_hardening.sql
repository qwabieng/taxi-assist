-- Production readiness hardening (docs/release/production-readiness-checklist.md, items 2-12).
--
-- Payments: amounts are verified against the quoted amount, confirmations are idempotent,
-- already-paid campaigns cannot be paid again, subscriptions are not duplicated.
-- Campaigns: partners cannot change money/impression columns or jump statuses directly.
-- Trial: welcome credits and trial window come from the existing ad_packages defaults and
-- fund one trial campaign per partner, independent of paid purchases.
-- Ads: delivery, view and reward RPCs only act for the trip's own rider and only deliver
-- paid/trial, approved, in-schedule campaigns. Riders can read only deliverable creatives.

-- ---------------------------------------------------------------------------
-- 1. Columns and constraints
-- ---------------------------------------------------------------------------
alter table public.media_partners
  add column if not exists welcome_credits_granted_at timestamptz,
  add column if not exists trial_campaign_claimed_at timestamptz;

alter table public.ad_campaigns
  add column if not exists is_trial boolean not null default false;

alter table public.ad_campaigns drop constraint if exists ad_campaigns_payment_status_check;
alter table public.ad_campaigns
  add constraint ad_campaigns_payment_status_check check (
    payment_status in ('pending', 'paid', 'trial', 'refunded')
  );

alter table public.partner_subscriptions drop constraint if exists partner_subscriptions_status_check;
alter table public.partner_subscriptions
  add constraint partner_subscriptions_status_check check (
    status in ('incomplete', 'trialing', 'active', 'past_due', 'canceled', 'paused')
  );

create table if not exists public.partner_credit_ledger (
  id uuid primary key default gen_random_uuid(),
  partner_id uuid not null references public.media_partners (id) on delete cascade,
  campaign_id uuid references public.ad_campaigns (campaign_id) on delete set null,
  direction text not null,
  credits integer not null,
  reason text not null,
  metadata jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  constraint partner_credit_ledger_direction_check check (direction in ('credit', 'debit')),
  constraint partner_credit_ledger_credits_positive check (credits > 0)
);

create index if not exists partner_credit_ledger_partner_idx
  on public.partner_credit_ledger (partner_id, created_at desc);

-- One welcome grant and one trial claim per partner, enforced by the database.
create unique index if not exists partner_credit_ledger_one_welcome
  on public.partner_credit_ledger (partner_id) where reason = 'welcome_credits';
create unique index if not exists partner_credit_ledger_one_trial_claim
  on public.partner_credit_ledger (partner_id) where reason = 'trial_campaign';

alter table public.partner_credit_ledger enable row level security;

drop policy if exists "partner_credit_ledger_select_member" on public.partner_credit_ledger;
create policy "partner_credit_ledger_select_member"
  on public.partner_credit_ledger for select to authenticated
  using (trip_private.is_partner_member(partner_id) or public.is_admin());

-- One rider view per campaign per trip.
do $$
begin
  if not exists (
    select 1 from public.ad_views
    where trip_id is not null and rider_id is not null
    group by campaign_id, trip_id, rider_id having count(*) > 1
  ) then
    create unique index if not exists ad_views_one_per_trip_campaign
      on public.ad_views (campaign_id, trip_id, rider_id)
      where trip_id is not null and rider_id is not null;
  else
    raise notice 'ad_views has duplicate trip views; unique index skipped, RPC lock still enforces one view';
  end if;
end;
$$;

-- One fare debit and one fare refund per trip.
do $$
begin
  if not exists (
    select 1 from public.wallet_transactions
    where type in ('TRIP_FARE', 'TRIP_FARE_REFUND') and reference is not null
    group by type, reference having count(*) > 1
  ) then
    create unique index if not exists wallet_transactions_one_trip_fare
      on public.wallet_transactions (type, reference)
      where type in ('TRIP_FARE', 'TRIP_FARE_REFUND') and reference is not null;
  else
    raise notice 'duplicate TRIP_FARE rows exist; unique index skipped, row locks still enforce one debit';
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- 2. Helpers
-- ---------------------------------------------------------------------------

-- True when the current request comes straight from a client (PostgREST anon/authenticated),
-- false inside SECURITY DEFINER functions, service-role calls and migrations.
create or replace function trip_private.is_client_write()
returns boolean
language sql
stable
as $$
  select current_user in ('anon', 'authenticated');
$$;

create or replace function trip_private.sa_today()
returns date
language sql
stable
as $$
  select (now() at time zone 'Africa/Johannesburg')::date;
$$;

-- A campaign may be delivered to riders right now.
create or replace function trip_private.campaign_is_deliverable(p_campaign_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1
    from public.ad_campaigns c
    join public.media_partners mp on mp.id = c.partner_id
    left join public.ad_creatives cr on cr.id = c.creative_id
    where c.campaign_id = p_campaign_id
      and c.status = 'ACTIVE'
      and c.payment_status in ('paid', 'trial')
      and mp.status = 'active'
      and (c.creative_id is null or cr.status = 'approved')
      and c.video_path is not null
      and c.video_path not like 'pending://%'
      and (c.start_date is null or c.start_date <= trip_private.sa_today())
      and (c.end_date is null or c.end_date >= trip_private.sa_today())
      and (not c.is_trial or mp.trial_ends_at > now())
      and coalesce(c.impressions_purchased, 0) + coalesce(c.impressions_bonus, 0) > coalesce(c.impressions_used, 0)
  );
$$;

-- Existing product rule (rider_app FareCalculator, 2026-07-14): R25 base + R10/km straight line,
-- minimum R35, estimate capped at R500.
create or replace function trip_private.compute_trip_fare(
  p_pickup_lat double precision,
  p_pickup_lng double precision,
  p_dropoff_lat double precision,
  p_dropoff_lng double precision
) returns numeric
language plpgsql
immutable
as $$
declare
  v_km double precision;
  v_total numeric;
begin
  if p_pickup_lat is null or p_pickup_lng is null or p_dropoff_lat is null or p_dropoff_lng is null then
    return null;
  end if;
  v_km := 2 * 6371.0 * asin(sqrt(
    power(sin(radians(p_dropoff_lat - p_pickup_lat) / 2), 2)
    + cos(radians(p_pickup_lat)) * cos(radians(p_dropoff_lat))
      * power(sin(radians(p_dropoff_lng - p_pickup_lng) / 2), 2)
  ));
  v_total := 25 + 10 * v_km::numeric;
  if v_total < 35 then v_total := 35; end if;
  if v_total > 500 then v_total := 500; end if;
  return round(v_total, 2);
end;
$$;

grant execute on function trip_private.compute_trip_fare(double precision, double precision, double precision, double precision) to authenticated;

-- ---------------------------------------------------------------------------
-- 3. Partner write guards (closes direct RLS updates of money and status)
-- ---------------------------------------------------------------------------
-- Runs as the caller (no SECURITY DEFINER) so current_user tells client writes apart from RPCs.
create or replace function trip_private.guard_ad_campaign_client_write()
returns trigger
language plpgsql
set search_path = public
as $$
declare
  v_creative_status text;
begin
  if not trip_private.is_client_write() or public.is_admin() then
    return new;
  end if;

  if tg_op = 'INSERT' then
    raise exception 'Create campaigns through partner_save_campaign_draft' using errcode = '42501';
  end if;

  if new.partner_id is distinct from old.partner_id
    or new.package_id is distinct from old.package_id
    or new.payment_status is distinct from old.payment_status
    or new.total_paid_cents is distinct from old.total_paid_cents
    or new.discount_cents is distinct from old.discount_cents
    or new.impressions_purchased is distinct from old.impressions_purchased
    or new.impressions_bonus is distinct from old.impressions_bonus
    or new.impressions_used is distinct from old.impressions_used
    or new.current_views is distinct from old.current_views
    or new.max_views is distinct from old.max_views
    or new.impression_cap is distinct from old.impression_cap
    or new.rider_payout_cents is distinct from old.rider_payout_cents
    or new.reward_per_view is distinct from old.reward_per_view
    or new.escrow_rider_cents is distinct from old.escrow_rider_cents
    or new.escrow_trip_cents is distinct from old.escrow_trip_cents
    or new.prelaunch_bonus_applied is distinct from old.prelaunch_bonus_applied
    or new.is_trial is distinct from old.is_trial
    or new.subscription_id is distinct from old.subscription_id
    or new.creative_id is distinct from old.creative_id
    or new.video_path is distinct from old.video_path
  then
    raise exception 'Billing and delivery fields can only change through Trip Media RPCs' using errcode = '42501';
  end if;

  if new.status is distinct from old.status then
    if old.status in ('DRAFT', 'REJECTED') and new.status = 'PENDING_REVIEW' then
      if old.payment_status not in ('paid', 'trial') then
        raise exception 'Complete payment or claim the trial before submitting' using errcode = '42501';
      end if;
      select status into v_creative_status from public.ad_creatives where id = old.creative_id;
      if v_creative_status is distinct from 'approved' then
        raise exception 'Linked creative must be approved before submission' using errcode = '42501';
      end if;
    elsif old.status = 'ACTIVE' and new.status = 'PAUSED' then
      null;
    elsif old.status = 'PAUSED' and new.status = 'ACTIVE' then
      -- Resume only campaigns that Trip already approved (activated_at set) and that are funded.
      if old.activated_at is null or old.payment_status not in ('paid', 'trial') then
        raise exception 'Only approved, funded campaigns can be resumed' using errcode = '42501';
      end if;
      new.activated_at := old.activated_at;
    elsif old.status in ('ACTIVE', 'PAUSED') and new.status = 'COMPLETED' then
      null;
    else
      raise exception 'Campaign status % cannot change to % from the partner portal', old.status, new.status
        using errcode = '42501';
    end if;
  end if;

  return new;
end;
$$;

drop trigger if exists ad_campaigns_guard_client_write on public.ad_campaigns;
create trigger ad_campaigns_guard_client_write
  before insert or update on public.ad_campaigns
  for each row execute function trip_private.guard_ad_campaign_client_write();

-- Runs as the caller (no SECURITY DEFINER) so current_user tells client writes apart from RPCs.
create or replace function trip_private.guard_media_partner_client_write()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  if not trip_private.is_client_write() or public.is_admin() then
    return new;
  end if;
  if new.promotional_credits_balance is distinct from old.promotional_credits_balance
    or new.impression_credits_balance is distinct from old.impression_credits_balance
    or new.trial_ends_at is distinct from old.trial_ends_at
    or new.prelaunch_bonus_claimed is distinct from old.prelaunch_bonus_claimed
    or new.welcome_credits_granted_at is distinct from old.welcome_credits_granted_at
    or new.trial_campaign_claimed_at is distinct from old.trial_campaign_claimed_at
    or new.status is distinct from old.status
  then
    raise exception 'Credits, trial and account status are managed by Trip' using errcode = '42501';
  end if;
  return new;
end;
$$;

drop trigger if exists media_partners_guard_client_write on public.media_partners;
create trigger media_partners_guard_client_write
  before update on public.media_partners
  for each row execute function trip_private.guard_media_partner_client_write();

-- ---------------------------------------------------------------------------
-- 4. Campaign payments
-- ---------------------------------------------------------------------------
create or replace function public.partner_prepare_campaign_payment(
  p_campaign_id uuid,
  p_partner_id uuid,
  p_payment_kind text default 'initial'
) returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_campaign public.ad_campaigns%rowtype;
  v_price jsonb;
  v_payment_id uuid;
  v_amount integer;
  v_impressions integer;
begin
  if auth.uid() is null then return jsonb_build_object('ok', false, 'error', 'not_authenticated'); end if;
  if trip_private.partner_role(p_partner_id) not in ('owner', 'admin', 'operator') then
    return jsonb_build_object('ok', false, 'error', 'not_authorized');
  end if;
  if p_payment_kind <> 'initial' then
    return jsonb_build_object('ok', false, 'error', 'use_topup_rpc');
  end if;

  select * into v_campaign from public.ad_campaigns
  where campaign_id = p_campaign_id and partner_id = p_partner_id for update;
  if v_campaign.campaign_id is null then return jsonb_build_object('ok', false, 'error', 'campaign_not_found'); end if;
  if v_campaign.payment_status <> 'pending' then
    return jsonb_build_object('ok', false, 'error', 'already_funded');
  end if;
  if v_campaign.status not in ('DRAFT', 'REJECTED') then
    return jsonb_build_object('ok', false, 'error', 'invalid_status');
  end if;

  v_impressions := coalesce(v_campaign.impressions_purchased, 0);
  v_price := public.compute_campaign_price_cents(v_campaign.package_id, v_impressions, p_partner_id);
  if coalesce((v_price->>'ok')::boolean, false) is not true then
    return jsonb_build_object('ok', false, 'error', coalesce(v_price->>'error', 'pricing_failed'));
  end if;
  v_amount := (v_price->>'total_cents')::integer;

  -- Reuse an open checkout for the same amount instead of piling up pending rows.
  select id into v_payment_id from public.campaign_payments
  where campaign_id = p_campaign_id and payment_kind = 'initial' and status = 'pending'
    and amount_cents = v_amount and impressions_count = v_impressions
  order by created_at desc limit 1;

  if v_payment_id is null then
    update public.campaign_payments set status = 'cancelled'
    where campaign_id = p_campaign_id and payment_kind = 'initial' and status = 'pending';

    insert into public.campaign_payments (
      campaign_id, partner_id, payment_kind, amount_cents, impressions_count, status
    ) values (
      p_campaign_id, p_partner_id, 'initial', v_amount, v_impressions, 'pending'
    ) returning id into v_payment_id;
  end if;

  return jsonb_build_object(
    'ok', true,
    'payment_id', v_payment_id,
    'amount_cents', v_amount,
    'm_payment_id', 'campaign:' || p_campaign_id::text || ':' || v_payment_id::text,
    'pricing', v_price
  );
end;
$$;

create or replace function public.partner_confirm_campaign_payment(
  p_campaign_id uuid,
  p_payment_id uuid,
  p_provider_payment_id text,
  p_amount_cents integer,
  p_status text default 'COMPLETE'
) returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_payment public.campaign_payments%rowtype;
  v_campaign public.ad_campaigns%rowtype;
  v_partner public.media_partners%rowtype;
  v_price jsonb;
  v_bonus integer;
  v_status text := upper(trim(coalesce(p_status, '')));
begin
  select * into v_payment from public.campaign_payments
  where id = p_payment_id and campaign_id = p_campaign_id and payment_kind = 'initial' for update;
  if v_payment.id is null then return jsonb_build_object('ok', false, 'error', 'payment_not_found'); end if;
  if v_payment.status = 'complete' then return jsonb_build_object('ok', true, 'already_confirmed', true); end if;

  if v_status <> 'COMPLETE' then
    update public.campaign_payments set
      status = case when v_status = 'CANCELLED' then 'cancelled' else 'failed' end,
      provider_payment_id = coalesce(p_provider_payment_id, provider_payment_id)
    where id = p_payment_id and status = 'pending';
    return jsonb_build_object('ok', false, 'error', 'payment_not_complete', 'provider_status', v_status);
  end if;

  if p_amount_cents is distinct from v_payment.amount_cents then
    update public.campaign_payments set
      status = 'failed',
      provider_payment_id = p_provider_payment_id,
      metadata = metadata || jsonb_build_object('amount_mismatch', jsonb_build_object('expected', v_payment.amount_cents, 'received', p_amount_cents))
    where id = p_payment_id;
    return jsonb_build_object('ok', false, 'error', 'amount_mismatch');
  end if;

  select * into v_campaign from public.ad_campaigns where campaign_id = p_campaign_id for update;
  if v_campaign.payment_status <> 'pending' then
    -- Campaign already funded by another payment; keep the money trail, do not fund twice.
    update public.campaign_payments set
      status = 'complete', provider_payment_id = p_provider_payment_id, confirmed_at = now(),
      metadata = metadata || jsonb_build_object('needs_refund', true, 'reason', 'campaign_already_funded')
    where id = p_payment_id;
    return jsonb_build_object('ok', false, 'error', 'campaign_already_funded', 'needs_refund', true);
  end if;

  select * into v_partner from public.media_partners where id = v_payment.partner_id for update;

  v_price := public.compute_campaign_price_cents(v_campaign.package_id, v_payment.impressions_count, v_payment.partner_id);
  v_bonus := case
    when v_partner.prelaunch_bonus_claimed is distinct from true then coalesce((v_price->>'bonus_impressions')::integer, 0)
    else 0
  end;

  update public.campaign_payments set
    status = 'complete',
    provider_payment_id = p_provider_payment_id,
    confirmed_at = now()
  where id = p_payment_id;

  update public.ad_campaigns set
    payment_status = 'paid',
    impressions_purchased = v_payment.impressions_count,
    total_paid_cents = v_payment.amount_cents,
    discount_cents = coalesce((v_price->>'discount_cents')::integer, discount_cents),
    impressions_bonus = case when v_bonus > 0 then v_bonus else impressions_bonus end,
    prelaunch_bonus_applied = case when v_bonus > 0 then true else prelaunch_bonus_applied end,
    updated_at = now()
  where campaign_id = p_campaign_id;

  if v_bonus > 0 then
    update public.media_partners set prelaunch_bonus_claimed = true, updated_at = now() where id = v_payment.partner_id;
  end if;

  return jsonb_build_object('ok', true, 'campaign_id', p_campaign_id, 'bonus_impressions', v_bonus);
end;
$$;

revoke all on function public.partner_confirm_campaign_payment(uuid, uuid, text, integer, text) from public, anon, authenticated;
grant execute on function public.partner_confirm_campaign_payment(uuid, uuid, text, integer, text) to service_role;

drop function if exists public.partner_confirm_impression_topup(uuid, uuid, text, integer);

create or replace function public.partner_confirm_impression_topup(
  p_campaign_id uuid,
  p_payment_id uuid,
  p_provider_payment_id text,
  p_amount_cents integer,
  p_status text default 'COMPLETE'
) returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_payment public.campaign_payments%rowtype;
  v_payout integer;
  v_status text := upper(trim(coalesce(p_status, '')));
begin
  select * into v_payment from public.campaign_payments
  where id = p_payment_id and campaign_id = p_campaign_id and payment_kind = 'topup' for update;
  if v_payment.id is null then return jsonb_build_object('ok', false, 'error', 'payment_not_found'); end if;
  if v_payment.status = 'complete' then return jsonb_build_object('ok', true, 'already_confirmed', true); end if;

  if v_status <> 'COMPLETE' then
    update public.campaign_payments set
      status = case when v_status = 'CANCELLED' then 'cancelled' else 'failed' end,
      provider_payment_id = coalesce(p_provider_payment_id, provider_payment_id)
    where id = p_payment_id and status = 'pending';
    return jsonb_build_object('ok', false, 'error', 'payment_not_complete', 'provider_status', v_status);
  end if;

  if p_amount_cents is distinct from v_payment.amount_cents then
    update public.campaign_payments set
      status = 'failed',
      provider_payment_id = p_provider_payment_id,
      metadata = metadata || jsonb_build_object('amount_mismatch', jsonb_build_object('expected', v_payment.amount_cents, 'received', p_amount_cents))
    where id = p_payment_id;
    return jsonb_build_object('ok', false, 'error', 'amount_mismatch');
  end if;

  perform 1 from public.ad_campaigns where campaign_id = p_campaign_id for update;

  update public.campaign_payments set status = 'complete', provider_payment_id = p_provider_payment_id, confirmed_at = now()
  where id = p_payment_id;

  select coalesce(rider_payout_cents, 0) into v_payout from public.ad_campaigns where campaign_id = p_campaign_id;

  update public.ad_campaigns set
    impressions_purchased = coalesce(impressions_purchased, 0) + v_payment.impressions_count,
    max_views = coalesce(max_views, 0) + v_payment.impressions_count,
    impression_cap = coalesce(impression_cap, 0) + v_payment.impressions_count,
    total_paid_cents = total_paid_cents + v_payment.amount_cents,
    escrow_rider_cents = escrow_rider_cents + (v_payment.impressions_count * v_payout),
    escrow_trip_cents = escrow_trip_cents + greatest(v_payment.amount_cents - (v_payment.impressions_count * v_payout), 0),
    updated_at = now()
  where campaign_id = p_campaign_id;

  return jsonb_build_object('ok', true);
end;
$$;

revoke all on function public.partner_confirm_impression_topup(uuid, uuid, text, integer, text) from public, anon, authenticated;
grant execute on function public.partner_confirm_impression_topup(uuid, uuid, text, integer, text) to service_role;

-- ---------------------------------------------------------------------------
-- 5. Starter subscription payments
-- ---------------------------------------------------------------------------
create or replace function public.partner_prepare_starter_subscription_payment(
  p_campaign_id uuid,
  p_partner_id uuid
) returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_campaign public.ad_campaigns%rowtype;
  v_pkg public.ad_packages%rowtype;
  v_sub_id uuid;
  v_payment_id uuid;
begin
  if auth.uid() is null then return jsonb_build_object('ok', false, 'error', 'not_authenticated'); end if;
  if trip_private.partner_role(p_partner_id) not in ('owner', 'admin', 'operator') then
    return jsonb_build_object('ok', false, 'error', 'not_authorized');
  end if;

  select * into v_campaign from public.ad_campaigns
  where campaign_id = p_campaign_id and partner_id = p_partner_id for update;
  if v_campaign.campaign_id is null then return jsonb_build_object('ok', false, 'error', 'campaign_not_found'); end if;
  if v_campaign.payment_status <> 'pending' then return jsonb_build_object('ok', false, 'error', 'already_funded'); end if;
  if v_campaign.status not in ('DRAFT', 'REJECTED') then return jsonb_build_object('ok', false, 'error', 'invalid_status'); end if;

  select * into v_pkg from public.ad_packages
  where id = v_campaign.package_id and package_kind = 'subscription' and is_active;
  if v_pkg.id is null then return jsonb_build_object('ok', false, 'error', 'invalid_subscription_package'); end if;

  -- One unpaid subscription per campaign, reused across checkout attempts.
  if v_campaign.subscription_id is not null then
    select id into v_sub_id from public.partner_subscriptions
    where id = v_campaign.subscription_id and status = 'incomplete';
  end if;
  if v_sub_id is null then
    insert into public.partner_subscriptions (partner_id, package_id, status)
    values (p_partner_id, v_pkg.id, 'incomplete')
    returning id into v_sub_id;

    update public.ad_campaigns set subscription_id = v_sub_id, updated_at = now()
    where campaign_id = p_campaign_id;
  end if;

  select id into v_payment_id from public.campaign_payments
  where campaign_id = p_campaign_id and payment_kind = 'subscription' and status = 'pending'
    and amount_cents = v_pkg.monthly_price_cents
  order by created_at desc limit 1;

  if v_payment_id is null then
    update public.campaign_payments set status = 'cancelled'
    where campaign_id = p_campaign_id and payment_kind = 'subscription' and status = 'pending';

    insert into public.campaign_payments (campaign_id, partner_id, amount_cents, status, payment_kind, impressions_count)
    values (p_campaign_id, p_partner_id, v_pkg.monthly_price_cents, 'pending', 'subscription', 0)
    returning id into v_payment_id;
  end if;

  return jsonb_build_object(
    'ok', true,
    'payment_id', v_payment_id,
    'm_payment_id', 'subscription:' || p_campaign_id::text || ':' || v_payment_id::text,
    'amount_cents', v_pkg.monthly_price_cents,
    'subscription_id', v_sub_id
  );
end;
$$;

create or replace function public.partner_confirm_starter_subscription_payment(
  p_campaign_id uuid,
  p_payment_id uuid,
  p_provider_payment_id text,
  p_amount_cents integer,
  p_status text
) returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_payment public.campaign_payments%rowtype;
  v_campaign public.ad_campaigns%rowtype;
  v_pkg public.ad_packages%rowtype;
  v_status text := upper(trim(coalesce(p_status, '')));
begin
  select * into v_payment from public.campaign_payments
  where id = p_payment_id and campaign_id = p_campaign_id and payment_kind = 'subscription' for update;
  if v_payment.id is null then return jsonb_build_object('ok', false, 'error', 'payment_not_found'); end if;
  if v_payment.status = 'complete' then return jsonb_build_object('ok', true, 'paid', true, 'already_confirmed', true); end if;

  if v_status not in ('COMPLETE', 'PAID') then
    update public.campaign_payments set
      status = case when v_status = 'CANCELLED' then 'cancelled' else 'failed' end,
      provider_payment_id = coalesce(p_provider_payment_id, provider_payment_id)
    where id = p_payment_id and status = 'pending';
    return jsonb_build_object('ok', true, 'paid', false);
  end if;

  if p_amount_cents is distinct from v_payment.amount_cents then
    update public.campaign_payments set
      status = 'failed',
      provider_payment_id = p_provider_payment_id,
      metadata = metadata || jsonb_build_object('amount_mismatch', jsonb_build_object('expected', v_payment.amount_cents, 'received', p_amount_cents))
    where id = p_payment_id;
    return jsonb_build_object('ok', false, 'error', 'amount_mismatch');
  end if;

  select * into v_campaign from public.ad_campaigns where campaign_id = p_campaign_id for update;
  select * into v_pkg from public.ad_packages where id = v_campaign.package_id;

  update public.campaign_payments set status = 'complete', provider_payment_id = p_provider_payment_id, confirmed_at = now()
  where id = p_payment_id;

  if v_campaign.payment_status <> 'pending' then
    update public.campaign_payments set metadata = metadata || jsonb_build_object('needs_refund', true, 'reason', 'campaign_already_funded')
    where id = p_payment_id;
    return jsonb_build_object('ok', false, 'error', 'campaign_already_funded', 'needs_refund', true);
  end if;

  update public.ad_campaigns set
    payment_status = 'paid',
    total_paid_cents = v_payment.amount_cents,
    updated_at = now()
  where campaign_id = p_campaign_id;

  if v_campaign.subscription_id is not null then
    update public.partner_subscriptions set
      status = 'active',
      provider_subscription_id = p_provider_payment_id,
      current_period_start = now(),
      current_period_end = now() + make_interval(days => coalesce(v_pkg.billing_interval_days, 30)),
      updated_at = now()
    where id = v_campaign.subscription_id;
  end if;

  perform trip_private.init_campaign_escrow(p_campaign_id);

  return jsonb_build_object('ok', true, 'paid', true);
end;
$$;

revoke all on function public.partner_confirm_starter_subscription_payment(uuid, uuid, text, integer, text) from public, anon, authenticated;
grant execute on function public.partner_confirm_starter_subscription_payment(uuid, uuid, text, integer, text) to service_role;

-- ---------------------------------------------------------------------------
-- 6. Free trial
-- ---------------------------------------------------------------------------

-- Grants the trial window and welcome credits once per partner. Values come from the
-- existing defaults on the Starter package (ad_packages.trial_days_default / welcome_credits_default).
create or replace function public.provision_partner_trial(p_partner_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_partner public.media_partners%rowtype;
  v_days integer;
  v_credits integer;
  v_starter uuid;
begin
  select * into v_partner from public.media_partners where id = p_partner_id for update;
  if v_partner.id is null then return jsonb_build_object('ok', false, 'error', 'partner_not_found'); end if;
  if v_partner.welcome_credits_granted_at is not null then
    return jsonb_build_object('ok', true, 'already_provisioned', true);
  end if;

  select id, coalesce(trial_days_default, 14), coalesce(welcome_credits_default, 1000)
  into v_starter, v_days, v_credits
  from public.ad_packages where slug = 'starter';
  v_days := coalesce(v_days, 14);
  v_credits := coalesce(v_credits, 1000);

  update public.media_partners set
    trial_ends_at = coalesce(trial_ends_at, now() + make_interval(days => v_days)),
    promotional_credits_balance = promotional_credits_balance + v_credits,
    welcome_credits_granted_at = now(),
    updated_at = now()
  where id = p_partner_id
  returning * into v_partner;

  insert into public.partner_credit_ledger (partner_id, direction, credits, reason, metadata)
  values (p_partner_id, 'credit', v_credits, 'welcome_credits', jsonb_build_object('trial_days', v_days));

  if v_starter is not null and not exists (
    select 1 from public.partner_subscriptions where partner_id = p_partner_id and status in ('trialing', 'active')
  ) then
    insert into public.partner_subscriptions (partner_id, package_id, status, current_period_start, current_period_end)
    values (p_partner_id, v_starter, 'trialing', now(), v_partner.trial_ends_at);
  end if;

  insert into public.partner_notifications (partner_id, kind, title, body, link)
  values (
    p_partner_id, 'success', 'Your free trial is ready',
    format('You have %s impression credits for one trial campaign until %s.', v_credits, to_char(v_partner.trial_ends_at at time zone 'Africa/Johannesburg', 'DD Mon YYYY')),
    '/dashboard/campaigns/new'
  );

  return jsonb_build_object('ok', true, 'credits', v_credits, 'trial_ends_at', v_partner.trial_ends_at);
end;
$$;

revoke all on function public.provision_partner_trial(uuid) from public, anon, authenticated;
grant execute on function public.provision_partner_trial(uuid) to service_role;

-- Eligibility for the partner's own trial claim (also used by the portal UI).
create or replace function public.partner_trial_status(p_partner_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_partner public.media_partners%rowtype;
  v_reason text;
begin
  if not trip_private.is_partner_member(p_partner_id) then
    return jsonb_build_object('ok', false, 'error', 'not_authorized');
  end if;
  select * into v_partner from public.media_partners where id = p_partner_id;

  v_reason := case
    when v_partner.status <> 'active' then 'partner_inactive'
    when v_partner.trial_campaign_claimed_at is not null then 'already_claimed'
    when v_partner.trial_ends_at is null then 'no_trial'
    when v_partner.trial_ends_at <= now() then 'trial_expired'
    when v_partner.promotional_credits_balance <= 0 then 'no_credits'
    else null
  end;

  return jsonb_build_object(
    'ok', true,
    'eligible', v_reason is null,
    'reason', v_reason,
    'credits', v_partner.promotional_credits_balance,
    'trial_ends_at', v_partner.trial_ends_at,
    'claimed_at', v_partner.trial_campaign_claimed_at
  );
end;
$$;

grant execute on function public.partner_trial_status(uuid) to authenticated;

-- Funds one draft campaign from welcome credits. No charge, no payment row. Paid purchases
-- never read or change these fields, so buying a campaign leaves the trial claim available.
create or replace function public.partner_claim_trial_campaign(
  p_campaign_id uuid,
  p_partner_id uuid
) returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_partner public.media_partners%rowtype;
  v_campaign public.ad_campaigns%rowtype;
  v_pkg public.ad_packages%rowtype;
  v_credits integer;
begin
  if auth.uid() is null then return jsonb_build_object('ok', false, 'error', 'not_authenticated'); end if;
  if trip_private.partner_role(p_partner_id) not in ('owner', 'admin', 'operator') then
    return jsonb_build_object('ok', false, 'error', 'not_authorized');
  end if;

  select * into v_partner from public.media_partners where id = p_partner_id for update;
  if v_partner.status <> 'active' then return jsonb_build_object('ok', false, 'error', 'partner_inactive'); end if;
  if v_partner.trial_campaign_claimed_at is not null then return jsonb_build_object('ok', false, 'error', 'already_claimed'); end if;
  if v_partner.trial_ends_at is null or v_partner.trial_ends_at <= now() then
    return jsonb_build_object('ok', false, 'error', 'trial_expired');
  end if;
  if v_partner.promotional_credits_balance <= 0 then return jsonb_build_object('ok', false, 'error', 'no_credits'); end if;

  select * into v_campaign from public.ad_campaigns
  where campaign_id = p_campaign_id and partner_id = p_partner_id for update;
  if v_campaign.campaign_id is null then return jsonb_build_object('ok', false, 'error', 'campaign_not_found'); end if;
  if v_campaign.status not in ('DRAFT', 'REJECTED') then return jsonb_build_object('ok', false, 'error', 'invalid_status'); end if;
  if v_campaign.payment_status <> 'pending' then return jsonb_build_object('ok', false, 'error', 'already_funded'); end if;

  select * into v_pkg from public.ad_packages where id = v_campaign.package_id;
  v_credits := v_partner.promotional_credits_balance;

  update public.media_partners set
    promotional_credits_balance = promotional_credits_balance - v_credits,
    trial_campaign_claimed_at = now(),
    updated_at = now()
  where id = p_partner_id;

  insert into public.partner_credit_ledger (partner_id, campaign_id, direction, credits, reason)
  values (p_partner_id, p_campaign_id, 'debit', v_credits, 'trial_campaign');

  update public.ad_campaigns set
    is_trial = true,
    payment_status = 'trial',
    impressions_purchased = v_credits,
    impressions_bonus = 0,
    total_paid_cents = 0,
    discount_cents = 0,
    rider_payout_cents = coalesce(v_pkg.rider_payout_cents, rider_payout_cents),
    end_date = least(coalesce(end_date, (v_partner.trial_ends_at at time zone 'Africa/Johannesburg')::date),
                     (v_partner.trial_ends_at at time zone 'Africa/Johannesburg')::date),
    updated_at = now()
  where campaign_id = p_campaign_id;

  -- Cancel any open checkout for this campaign so it cannot be paid on top of the trial.
  update public.campaign_payments set status = 'cancelled'
  where campaign_id = p_campaign_id and status = 'pending';

  return jsonb_build_object('ok', true, 'campaign_id', p_campaign_id, 'impressions', v_credits);
end;
$$;

grant execute on function public.partner_claim_trial_campaign(uuid, uuid) to authenticated;

-- Existing partners created before this migration never received their welcome credits.
do $$
declare
  v_id uuid;
begin
  for v_id in select id from public.media_partners where welcome_credits_granted_at is null loop
    perform public.provision_partner_trial(v_id);
  end loop;
end;
$$;

-- ---------------------------------------------------------------------------
-- 7. Admin approval accepts trial funding; cancellation needs membership
-- ---------------------------------------------------------------------------
create or replace function public.admin_set_campaign_status (
  p_campaign_id uuid,
  p_status text,
  p_reason text default null
) returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_campaign public.ad_campaigns%rowtype;
  v_now timestamptz := now();
begin
  if auth.uid () is null then
    return jsonb_build_object('ok', false, 'error', 'not_authenticated');
  end if;
  if public.is_admin () is distinct from true then
    return jsonb_build_object('ok', false, 'error', 'not_authorized');
  end if;

  if p_status not in ('PAUSED', 'ACTIVE', 'FORCE_STOPPED', 'REJECTED') then
    return jsonb_build_object('ok', false, 'error', 'invalid_status');
  end if;

  if p_status in ('FORCE_STOPPED', 'REJECTED') and nullif(trim(p_reason), '') is null then
    return jsonb_build_object('ok', false, 'error', 'reason_required');
  end if;

  select * into v_campaign from public.ad_campaigns where campaign_id = p_campaign_id for update;
  if v_campaign.campaign_id is null then
    return jsonb_build_object('ok', false, 'error', 'campaign_not_found');
  end if;

  if p_status = 'ACTIVE' and v_campaign.payment_status not in ('paid', 'trial') then
    return jsonb_build_object('ok', false, 'error', 'payment_not_confirmed');
  end if;

  update public.ad_campaigns
  set
    status = p_status,
    review_note = case when p_status = 'REJECTED' then nullif(trim(p_reason), '') else review_note end,
    last_admin_action_at = v_now,
    last_admin_action_by = auth.uid (),
    force_stop_reason = case when p_status = 'FORCE_STOPPED' then nullif(trim(p_reason), '') else force_stop_reason end,
    force_stopped_at = case when p_status = 'FORCE_STOPPED' then v_now else force_stopped_at end,
    force_stopped_by = case when p_status = 'FORCE_STOPPED' then auth.uid () else force_stopped_by end,
    activated_at = case when p_status = 'ACTIVE' and activated_at is null then v_now else activated_at end,
    updated_at = v_now
  where campaign_id = p_campaign_id;

  if p_status = 'ACTIVE' and v_campaign.activated_at is null then
    perform trip_private.init_campaign_escrow(p_campaign_id);
  end if;

  perform public.admin_audit_log(
    'campaign.' || lower(p_status),
    'ad_campaigns',
    p_campaign_id,
    p_reason,
    jsonb_build_object('partner_id', v_campaign.partner_id, 'previous_status', v_campaign.status, 'new_status', p_status)
  );

  if v_campaign.partner_id is not null then
    insert into public.partner_notifications (partner_id, kind, title, body, link)
    values (
      v_campaign.partner_id,
      case when p_status = 'ACTIVE' then 'success' when p_status = 'REJECTED' then 'error' else 'warning' end,
      case
        when p_status = 'PAUSED' then 'Campaign paused by Trip'
        when p_status = 'ACTIVE' then 'Campaign approved'
        when p_status = 'FORCE_STOPPED' then 'Campaign force-stopped by Trip'
        when p_status = 'REJECTED' then 'Campaign rejected'
        else 'Campaign status updated'
      end,
      coalesce(nullif(trim(p_reason), ''), 'Open the campaign to see details.'),
      '/dashboard/campaigns/' || p_campaign_id::text
    );
  end if;

  return jsonb_build_object('ok', true, 'campaign_id', p_campaign_id, 'status', p_status);
end;
$$;

create or replace function public.partner_request_campaign_cancellation(
  p_campaign_id uuid,
  p_partner_id uuid,
  p_reason text
) returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null then return jsonb_build_object('ok', false, 'error', 'not_authenticated'); end if;
  if trip_private.partner_role(p_partner_id) not in ('owner', 'admin', 'operator') then
    return jsonb_build_object('ok', false, 'error', 'not_authorized');
  end if;
  if nullif(trim(p_reason), '') is null then return jsonb_build_object('ok', false, 'error', 'reason_required'); end if;

  update public.ad_campaigns set
    status = 'CANCELLATION_PENDING',
    cancellation_reason = trim(p_reason),
    updated_at = now()
  where campaign_id = p_campaign_id
    and partner_id = p_partner_id
    and status in ('ACTIVE', 'PAUSED', 'PENDING_REVIEW');

  if not found then return jsonb_build_object('ok', false, 'error', 'not_cancellable'); end if;
  return jsonb_build_object('ok', true);
end;
$$;

-- ---------------------------------------------------------------------------
-- 8. Ad delivery, views, clicks, rewards
-- ---------------------------------------------------------------------------
create or replace function public.get_next_ads_for_trip(p_trip_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_trip public.trips%rowtype;
  v_paid_count integer;
  v_partner_ad record;
  v_internal_ad record;
  v_ads jsonb := '[]'::jsonb;
begin
  select * into v_trip from public.trips where trip_id = p_trip_id;
  if v_trip.trip_id is null then return jsonb_build_object('ok', false, 'error', 'trip_not_found'); end if;
  if auth.role() <> 'service_role' and v_trip.rider_id is distinct from auth.uid() then
    return jsonb_build_object('ok', false, 'error', 'not_your_trip');
  end if;
  if v_trip.status <> 'IN_PROGRESS' then
    return jsonb_build_object('ok', true, 'ads', '[]'::jsonb);
  end if;

  select count(*) into v_paid_count
  from public.ad_views av
  join public.ad_campaigns c on c.campaign_id = av.campaign_id
  where av.trip_id = p_trip_id and c.partner_id is not null and av.state <> 'REJECTED';

  select c.campaign_id, c.video_path, c.advertiser, c.destination_type, c.destination_value,
         p.max_duration_seconds, p.skip_after_seconds
  into v_partner_ad
  from public.ad_campaigns c
  join public.ad_packages p on p.id = c.package_id
  where c.partner_id is not null
    and trip_private.campaign_is_deliverable(c.campaign_id)
    and not exists (
      select 1 from public.ad_views av0
      where av0.campaign_id = c.campaign_id and av0.trip_id = p_trip_id
    )
    and (
      p.package_kind <> 'subscription'
      or p.daily_impression_cap is null
      or (
        select count(*) from public.ad_views av2
        where av2.campaign_id = c.campaign_id
          and av2.created_at >= (trip_private.sa_today()::timestamp at time zone 'Africa/Johannesburg')
          and av2.state <> 'REJECTED'
      ) < p.daily_impression_cap
    )
  order by random()
  limit 1;

  if v_partner_ad.campaign_id is not null then
    v_ads := v_ads || jsonb_build_object(
      'campaign_id', v_partner_ad.campaign_id,
      'video_path', v_partner_ad.video_path,
      'storage_bucket', 'partner-ad-creatives',
      'advertiser', v_partner_ad.advertiser,
      'destination_type', v_partner_ad.destination_type,
      'destination_value', v_partner_ad.destination_value,
      'max_duration_seconds', v_partner_ad.max_duration_seconds,
      'skip_after_seconds', v_partner_ad.skip_after_seconds,
      'ad_kind', 'partner'
    );
  end if;

  if v_paid_count > 0 and mod(v_paid_count, 2) = 0 then
    select id, storage_path, title, cta_url, duration_seconds
    into v_internal_ad
    from public.internal_trip_ads
    where status = 'active'
    order by sort_order, random()
    limit 1;

    if v_internal_ad.id is not null then
      v_ads := v_ads || jsonb_build_object(
        'id', v_internal_ad.id,
        'video_path', v_internal_ad.storage_path,
        'storage_bucket', 'partner-ad-creatives',
        'advertiser', v_internal_ad.title,
        'cta_url', v_internal_ad.cta_url,
        'max_duration_seconds', v_internal_ad.duration_seconds,
        'skip_after_seconds', 5,
        'ad_kind', 'internal'
      );
    end if;
  end if;

  return jsonb_build_object('ok', true, 'ads', v_ads);
end;
$$;

revoke all on function public.get_next_ads_for_trip(uuid) from public, anon;
grant execute on function public.get_next_ads_for_trip(uuid) to authenticated, service_role;

-- p_rider_id is kept for client compatibility but ignored: the rider is always auth.uid().
create or replace function public.record_ad_view_event(
  p_trip_id uuid,
  p_rider_id uuid,
  p_campaign_id uuid,
  p_event text,
  p_watched_seconds integer default null,
  p_rating smallint default null,
  p_comment text default null
) returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_rider uuid := auth.uid();
  v_trip public.trips%rowtype;
  v_campaign public.ad_campaigns%rowtype;
  v_pkg public.ad_packages%rowtype;
  v_view public.ad_views%rowtype;
  v_daily_count integer;
  v_is_valid boolean := false;
  v_skip_after integer;
  v_updated integer;
begin
  if v_rider is null then return jsonb_build_object('ok', false, 'error', 'not_authenticated'); end if;

  select * into v_trip from public.trips where trip_id = p_trip_id;
  if v_trip.trip_id is null or v_trip.rider_id is distinct from v_rider then
    return jsonb_build_object('ok', false, 'error', 'not_your_trip');
  end if;
  if v_trip.status not in ('IN_PROGRESS', 'COMPLETED') then
    return jsonb_build_object('ok', false, 'error', 'trip_not_in_progress');
  end if;

  select * into v_campaign from public.ad_campaigns where campaign_id = p_campaign_id for update;
  if v_campaign.campaign_id is null then return jsonb_build_object('ok', false, 'error', 'campaign_not_found'); end if;

  select * into v_view from public.ad_views
  where campaign_id = p_campaign_id and trip_id = p_trip_id and rider_id = v_rider
  order by created_at desc limit 1
  for update;

  select * into v_pkg from public.ad_packages where id = v_campaign.package_id;
  v_skip_after := coalesce(v_pkg.skip_after_seconds, 5);

  if p_event = 'STARTED' then
    if v_view.ad_view_id is not null then
      return jsonb_build_object('ok', true, 'ad_view_id', v_view.ad_view_id, 'skip_after_seconds', v_skip_after, 'existing', true);
    end if;
    if v_trip.status <> 'IN_PROGRESS' or not trip_private.campaign_is_deliverable(p_campaign_id) then
      return jsonb_build_object('ok', false, 'error', 'campaign_not_active');
    end if;
    if v_pkg.package_kind = 'subscription' and v_pkg.daily_impression_cap is not null then
      select count(*) into v_daily_count from public.ad_views av
      where av.campaign_id = p_campaign_id
        and av.created_at >= (trip_private.sa_today()::timestamp at time zone 'Africa/Johannesburg')
        and av.state <> 'REJECTED';
      if v_daily_count >= v_pkg.daily_impression_cap then
        return jsonb_build_object('ok', false, 'error', 'daily_cap_reached');
      end if;
    end if;
    insert into public.ad_views (campaign_id, trip_id, rider_id, state)
    values (p_campaign_id, p_trip_id, v_rider, 'STARTED')
    returning * into v_view;
    return jsonb_build_object('ok', true, 'ad_view_id', v_view.ad_view_id, 'skip_after_seconds', v_skip_after);
  end if;

  if v_view.ad_view_id is null then return jsonb_build_object('ok', false, 'error', 'view_not_started'); end if;
  if v_view.state <> 'STARTED' then
    return jsonb_build_object('ok', true, 'valid', v_view.state in ('WATCHED', 'RATED', 'CREDITED'), 'ad_view_id', v_view.ad_view_id, 'existing', true);
  end if;

  if p_event = 'COMPLETED' then
    v_is_valid := coalesce(p_watched_seconds, 0) >= least(coalesce(v_pkg.max_duration_seconds, 999), v_skip_after)
      or coalesce(p_watched_seconds, 0) >= v_skip_after;
  elsif p_event = 'SKIPPED' then
    v_is_valid := coalesce(p_watched_seconds, 0) >= v_skip_after;
  elsif p_event = 'ABANDONED' then
    v_is_valid := false;
  else
    return jsonb_build_object('ok', false, 'error', 'invalid_event');
  end if;

  -- Watched time cannot exceed the time since the view started.
  if coalesce(p_watched_seconds, 0) > extract(epoch from (now() - v_view.created_at)) + 2 then
    v_is_valid := false;
  end if;

  if not v_is_valid then
    update public.ad_views set state = 'REJECTED', watched_at = now() where ad_view_id = v_view.ad_view_id;
    return jsonb_build_object('ok', true, 'valid', false, 'ad_view_id', v_view.ad_view_id);
  end if;

  -- Atomic impression decrement: only succeeds while impressions remain.
  update public.ad_campaigns set
    impressions_used = coalesce(impressions_used, 0) + 1,
    current_views = coalesce(current_views, 0) + 1,
    updated_at = now()
  where campaign_id = p_campaign_id
    and coalesce(impressions_purchased, 0) + coalesce(impressions_bonus, 0) > coalesce(impressions_used, 0);
  get diagnostics v_updated = row_count;

  if v_updated = 0 then
    update public.ad_views set state = 'REJECTED', watched_at = now() where ad_view_id = v_view.ad_view_id;
    return jsonb_build_object('ok', true, 'valid', false, 'error', 'no_impressions_remaining', 'ad_view_id', v_view.ad_view_id);
  end if;

  update public.ad_views set
    state = case when p_rating is not null then 'RATED' else 'WATCHED' end,
    rating = coalesce(p_rating, rating),
    comment = coalesce(p_comment, comment),
    watched_at = now()
  where ad_view_id = v_view.ad_view_id;

  insert into public.campaign_impression_ledger (campaign_id, partner_id, ad_view_id, direction, impressions, reason)
  values (p_campaign_id, v_campaign.partner_id, v_view.ad_view_id, 'debit', 1, 'valid_impression');

  return jsonb_build_object('ok', true, 'valid', true, 'ad_view_id', v_view.ad_view_id);
end;
$$;

revoke all on function public.record_ad_view_event(uuid, uuid, uuid, text, integer, smallint, text) from public, anon;
grant execute on function public.record_ad_view_event(uuid, uuid, uuid, text, integer, smallint, text) to authenticated, service_role;

create or replace function public.record_ad_click(
  p_campaign_id uuid,
  p_trip_id uuid,
  p_rider_id uuid,
  p_destination_type text,
  p_destination_value text
) returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_campaign public.ad_campaigns%rowtype;
begin
  if auth.uid() is null then return jsonb_build_object('ok', false, 'error', 'not_authenticated'); end if;
  if not exists (
    select 1 from public.ad_views av
    where av.campaign_id = p_campaign_id and av.trip_id = p_trip_id and av.rider_id = auth.uid()
  ) then
    return jsonb_build_object('ok', false, 'error', 'view_not_found');
  end if;

  select * into v_campaign from public.ad_campaigns where campaign_id = p_campaign_id;
  if v_campaign.campaign_id is null or v_campaign.destination_type is null then
    return jsonb_build_object('ok', false, 'error', 'campaign_not_found');
  end if;

  insert into public.ad_click_events (campaign_id, partner_id, trip_id, rider_id, destination_type, destination_value)
  values (p_campaign_id, v_campaign.partner_id, p_trip_id, auth.uid(), v_campaign.destination_type, v_campaign.destination_value);

  return jsonb_build_object('ok', true);
end;
$$;

revoke all on function public.record_ad_click(uuid, uuid, uuid, text, text) from public, anon;
grant execute on function public.record_ad_click(uuid, uuid, uuid, text, text) to authenticated, service_role;

create or replace function public.finalize_trip_ad_rewards(p_trip_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_trip public.trips%rowtype;
  v_view record;
  v_campaign public.ad_campaigns%rowtype;
  v_wallet public.wallets%rowtype;
  v_amount numeric(12, 2);
  v_payout_cents integer;
  v_multiplier numeric;
  v_total numeric(12, 2) := 0;
  v_count integer := 0;
begin
  select * into v_trip from public.trips where trip_id = p_trip_id for update;
  if v_trip.trip_id is null then return jsonb_build_object('ok', false, 'error', 'trip_not_found'); end if;
  if auth.role() <> 'service_role' and v_trip.rider_id is distinct from auth.uid() then
    return jsonb_build_object('ok', false, 'error', 'not_your_trip');
  end if;
  if v_trip.status <> 'COMPLETED' then
    return jsonb_build_object('ok', false, 'error', 'trip_not_completed');
  end if;

  v_multiplier := trip_private.rider_payout_multiplier();

  for v_view in
    select av.* from public.ad_views av
    where av.trip_id = p_trip_id and av.rider_id = v_trip.rider_id and av.state in ('WATCHED', 'RATED')
    for update
  loop
    select * into v_campaign from public.ad_campaigns where campaign_id = v_view.campaign_id for update;
    v_payout_cents := round(
      coalesce(v_campaign.rider_payout_cents, round(v_campaign.reward_per_view * 100)::integer, 0) * v_multiplier
    )::integer;
    v_amount := v_payout_cents / 100.0;

    if v_amount <= 0 then
      update public.ad_views set state = 'CREDITED' where ad_view_id = v_view.ad_view_id;
      continue;
    end if;

    select * into v_wallet from public.wallets where profile_id = v_trip.rider_id and wallet_type = 'RIDER' for update;
    if v_wallet.wallet_id is null then
      insert into public.wallets (profile_id, wallet_type) values (v_trip.rider_id, 'RIDER') returning * into v_wallet;
    end if;

    insert into public.wallet_transactions (wallet_id, direction, amount, type, reference, metadata)
    values (
      v_wallet.wallet_id, 'CREDIT', v_amount, 'AD_REWARD', v_view.ad_view_id::text,
      jsonb_build_object('campaign_id', v_view.campaign_id, 'trip_id', p_trip_id, 'payout_multiplier', v_multiplier)
    );

    update public.wallets set balance = balance + v_amount, updated_at = now() where wallet_id = v_wallet.wallet_id;
    update public.ad_views set state = 'CREDITED' where ad_view_id = v_view.ad_view_id;
    update public.ad_campaigns set
      escrow_rider_cents = greatest(escrow_rider_cents - v_payout_cents, 0),
      updated_at = now()
    where campaign_id = v_view.campaign_id;

    v_total := v_total + v_amount;
    v_count := v_count + 1;
  end loop;

  return jsonb_build_object('ok', true, 'credited_count', v_count, 'total_amount', v_total);
end;
$$;

revoke all on function public.finalize_trip_ad_rewards(uuid) from public, anon;
grant execute on function public.finalize_trip_ad_rewards(uuid) to authenticated, service_role;

-- Riders may read only creatives that are currently deliverable (signed URL playback).
drop policy if exists "partner_creatives_select_deliverable" on storage.objects;
create policy "partner_creatives_select_deliverable"
  on storage.objects for select to authenticated
  using (
    bucket_id = 'partner-ad-creatives'
    and (
      exists (
        select 1 from public.ad_campaigns c
        where c.video_path = storage.objects.name
          and c.status = 'ACTIVE'
          and c.payment_status in ('paid', 'trial')
      )
      or exists (
        select 1 from public.internal_trip_ads ia
        where ia.storage_path = storage.objects.name and ia.status = 'active'
      )
    )
  );

-- ---------------------------------------------------------------------------
-- 9. Trip fare and wallet integrity
-- ---------------------------------------------------------------------------
create or replace function trip_private.trips_set_server_fare()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if tg_op = 'INSERT' then
    if new.rider_id is not null and new.pickup_lat is not null and new.dropoff_lat is not null then
      new.estimated_fare := trip_private.compute_trip_fare(new.pickup_lat, new.pickup_lng, new.dropoff_lat, new.dropoff_lng);
    end if;
    return new;
  end if;

  if new.status = 'COMPLETED' and old.status is distinct from 'COMPLETED' then
    if upper(coalesce(new.payment_method, '')) = 'WALLET' then
      -- Wallet trips were prepaid at request time; the completed fare is what was charged.
      new.final_fare := old.estimated_fare;
    elsif new.final_fare is null or new.final_fare <= 0 then
      new.final_fare := old.estimated_fare;
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists trips_set_server_fare on public.trips;
create trigger trips_set_server_fare
  before insert or update of status, final_fare on public.trips
  for each row execute function trip_private.trips_set_server_fare();

create or replace function trip_private.debit_trip_fare(p_trip_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_trip public.trips%rowtype;
  v_wallet public.wallets%rowtype;
begin
  select * into v_trip from public.trips where trip_id = p_trip_id;
  if v_trip.trip_id is null or v_trip.rider_id is null then
    return jsonb_build_object('ok', false, 'error', 'Trip not found');
  end if;
  if upper(coalesce(v_trip.payment_method, '')) <> 'WALLET' or coalesce(v_trip.estimated_fare, 0) <= 0 then
    return jsonb_build_object('ok', true, 'debited', 0, 'skipped', true);
  end if;

  select * into v_wallet from public.wallets
  where profile_id = v_trip.rider_id and wallet_type = 'RIDER' for update;
  if v_wallet.wallet_id is null then
    raise exception 'Wallet not found' using errcode = 'P0001';
  end if;

  if exists (
    select 1 from public.wallet_transactions
    where wallet_id = v_wallet.wallet_id and type = 'TRIP_FARE' and reference = p_trip_id::text
  ) then
    return jsonb_build_object('ok', true, 'already_debited', true, 'balance', v_wallet.balance);
  end if;

  if v_wallet.balance < v_trip.estimated_fare then
    raise exception 'Insufficient wallet balance' using errcode = 'P0001';
  end if;

  update public.wallets set balance = balance - v_trip.estimated_fare, updated_at = now()
  where wallet_id = v_wallet.wallet_id;

  insert into public.wallet_transactions (wallet_id, direction, amount, type, reference, metadata, created_by)
  values (v_wallet.wallet_id, 'DEBIT', v_trip.estimated_fare, 'TRIP_FARE', p_trip_id::text,
          jsonb_build_object('trip_id', p_trip_id), v_trip.rider_id);

  return jsonb_build_object('ok', true, 'debited', v_trip.estimated_fare, 'balance', v_wallet.balance - v_trip.estimated_fare);
end;
$$;

create or replace function trip_private.trips_wallet_settlement()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_debit public.wallet_transactions%rowtype;
begin
  if tg_op = 'INSERT' then
    if upper(coalesce(new.payment_method, '')) = 'WALLET' then
      perform trip_private.debit_trip_fare(new.trip_id);
    end if;
    return null;
  end if;

  if new.status = 'CANCELLED' and old.status is distinct from 'CANCELLED' then
    select wt.* into v_debit from public.wallet_transactions wt
    where wt.type = 'TRIP_FARE' and wt.reference = new.trip_id::text
    limit 1;

    if v_debit.tx_id is not null and not exists (
      select 1 from public.wallet_transactions
      where type = 'TRIP_FARE_REFUND' and reference = new.trip_id::text
    ) then
      update public.wallets set balance = balance + v_debit.amount, updated_at = now()
      where wallet_id = v_debit.wallet_id;

      insert into public.wallet_transactions (wallet_id, direction, amount, type, reference, metadata)
      values (v_debit.wallet_id, 'CREDIT', v_debit.amount, 'TRIP_FARE_REFUND', new.trip_id::text,
              jsonb_build_object('trip_id', new.trip_id, 'cancel_reason', new.cancel_reason));
    end if;
  end if;
  return null;
end;
$$;

drop trigger if exists trips_wallet_settlement on public.trips;
create trigger trips_wallet_settlement
  after insert or update of status on public.trips
  for each row execute function trip_private.trips_wallet_settlement();

-- Kept for older rider builds: debits the server fare once, ignores the client amount.
create or replace function public.rider_debit_wallet_for_trip(p_trip_id uuid, p_amount numeric)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_trip public.trips%rowtype;
begin
  if auth.uid () is null then
    return jsonb_build_object('ok', false, 'error', 'Not authenticated');
  end if;
  select * into v_trip from public.trips where trip_id = p_trip_id;
  if v_trip.trip_id is null then
    return jsonb_build_object('ok', false, 'error', 'Trip not found');
  end if;
  if v_trip.rider_id is distinct from auth.uid () then
    return jsonb_build_object('ok', false, 'error', 'Not your trip');
  end if;
  if v_trip.status in ('CANCELLED', 'NO_SHOW') then
    return jsonb_build_object('ok', false, 'error', 'Trip is not active');
  end if;
  return trip_private.debit_trip_fare(p_trip_id);
end;
$$;

-- ---------------------------------------------------------------------------
-- 10. Misc grants
-- ---------------------------------------------------------------------------
revoke all on function public.expire_approved_documents() from public, anon, authenticated;
grant execute on function public.expire_approved_documents() to service_role;
