-- trip_private.partner_role() returned NULL for callers who are not members of the partner.
-- RPCs guard with `if partner_role(p) not in ('owner','admin','operator') then <deny>`,
-- and `NULL not in (...)` is NULL, so the deny branch was skipped and non-members got through
-- (found by supabase/tests/payments_trial_ads_hardening.test.sql on staging).
--
-- Returning 'none' instead of NULL closes every such guard at once. All other callers
-- (RLS policies) use `partner_role(p) in (...)`, which behaves the same for 'none' and NULL.

create or replace function trip_private.partner_role(p_partner_id uuid)
returns text
language sql
security definer
set search_path = public
stable
as $$
  select coalesce((
    select pm.role
    from public.partner_members pm
    where pm.partner_id = p_partner_id
      and pm.user_id = auth.uid()
      and pm.joined_at is not null
    limit 1
  ), 'none');
$$;

grant execute on function trip_private.partner_role(uuid) to authenticated;
