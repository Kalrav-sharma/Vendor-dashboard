-- Lexcru / vendor PO tracker — Supabase schema + Row Level Security
--
-- Run this once in the Supabase SQL Editor (Project → SQL Editor → New query)
-- right after creating the project. Safe to re-run (uses IF NOT EXISTS /
-- CREATE OR REPLACE / DROP POLICY IF EXISTS throughout).
--
-- Data model:
--   profiles          — one row per login, 1:1 with auth.users via id.
--                        role is one of:
--                          'vendor'     — scoped to vendor_code (their own
--                                         data only)
--                          'admin'      — full access to everything,
--                                         including creating new logins
--                                         (vendor AND internal-staff)
--                          'management' — full access to everything EXCEPT
--                                         creating new logins
--                          'operations' — PO Tracking + SKU Level Data only,
--                                         across all vendors
--                          'finance'    — Payment Dashboard only, across all
--                                         vendors
--                        vendor_code is null for every role except 'vendor'
--                        — that's the only thing that scopes what a vendor
--                        can see. The other four roles are collectively
--                        "internal staff" (see is_internal_staff() below)
--                        and are never scoped to one vendor.
--   purchase_orders   — one row per PO, written only by the GitHub Actions
--                        pipeline (via the service_role key, which bypasses
--                        RLS entirely — there is deliberately no INSERT/
--                        UPDATE policy for normal logins on this table).
--   grns              — one row per GRN, same write path as purchase_orders.
--                        vendor_code is denormalized here (copied from the
--                        parent PO) purely so its RLS policy doesn't need a
--                        join, not because it can differ from the PO's.
--   po_items           — one row per SKU line item on a PO (qty ordered/
--                        received/pending/rejected, pricing). Same write
--                        path and denormalized vendor_code as purchase_orders.
--   grn_items          — one row per SKU line item on a GRN. Same pattern.
--
-- Access model:
--   - A vendor login can SELECT only rows whose vendor_code matches their
--     own profile's vendor_code.
--   - Any internal-staff login (admin/management/operations/finance) can
--     SELECT everything -- RLS itself doesn't distinguish between these
--     four; which PAGES each one actually sees is enforced in the frontend
--     (AdminApp.vue), and which one can CREATE new logins is enforced in
--     the admin-create-vendor / admin-manage-team Edge Functions.
--   - Nobody except service_role can INSERT/UPDATE/DELETE anywhere — all
--     writes happen server-side (the Actions pipeline for PO/GRN data, the
--     admin Edge Functions for vendor/internal-staff accounts).

-- ---------------------------------------------------------------------
-- profiles
--
-- Created before is_admin() below: is_admin() is a LANGUAGE SQL function,
-- and unlike plpgsql, Postgres validates a SQL-language function body
-- (including that referenced tables actually exist) at CREATE FUNCTION
-- time, not just at call time. It has to be defined after profiles.
-- ---------------------------------------------------------------------
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  role text not null check (role in ('admin', 'vendor', 'management', 'operations', 'finance')),
  vendor_code text,          -- required for role='vendor', null for every other role
  vendor_name text,          -- display name only -- e.g. "LEXCRU WATER TECH PVT LTD" for a
                              -- vendor, or just the person's name for internal staff
  email text,                -- denormalized copy of auth.users.email, for admin display only
  contact_name text,         -- the actual person at the vendor this login is for
  contact_mobile text,
  revoked boolean not null default false,  -- display-only mirror of the real
                              -- enforcement, which is a Supabase Auth ban set
                              -- server-side by the admin-create-vendor Edge
                              -- Function -- this column can't itself block
                              -- login, it only lets the admin console show
                              -- correct Revoke/Restore state without needing
                              -- service_role access to check it
  must_change_password boolean not null default false,  -- true for a vendor
                              -- login just created with the shared default
                              -- temp password (see admin-create-vendor's
                              -- DEFAULT_TEMP_PASSWORD) -- the frontend gates
                              -- on this to force a real password before
                              -- showing anything else; cleared by
                              -- mark_password_changed() once they set one
  created_at timestamptz not null default now()
);

-- profiles already existed before these columns were added, so "create
-- table if not exists" above won't retroactively add them on an
-- already-deployed database -- these do, and are a no-op if already there.
alter table public.profiles add column if not exists revoked boolean not null default false;
alter table public.profiles add column if not exists contact_name text;
alter table public.profiles add column if not exists contact_mobile text;
alter table public.profiles add column if not exists must_change_password boolean not null default false;

-- Forces the one-time "confirm your real email" gate in VendorApp.vue.
-- Default true (not false, unlike must_change_password above) is deliberate:
-- every vendor login that already existed when this column was added was
-- created with a placeholder/dummy email (see admin-create-vendor), so
-- Postgres backfilling every pre-existing row to true here is exactly what's
-- wanted -- it's a one-time effect of the ALTER itself, not a statement that
-- re-runs, so a later re-paste of this file can't re-flip anyone who has
-- already cleared it back to true. New vendor logins also default to true
-- for the same reason (a fresh admin-create-vendor call still hands the
-- vendor a login registered under whatever email the admin typed, not
-- necessarily the vendor's own) -- cleared to false by vendor-change-email
-- once the vendor sets their own address.
alter table public.profiles add column if not exists must_change_email boolean not null default true;

-- profiles.role's check constraint was originally just ('admin', 'vendor')
-- -- widen it for an already-deployed database (Postgres auto-names an
-- inline column check constraint "<table>_<column>_check", so this is safe
-- to target by that name). A no-op on a fresh install, which already gets
-- the wider constraint from the create table above.
alter table public.profiles drop constraint if exists profiles_role_check;
alter table public.profiles add constraint profiles_role_check
  check (role in ('admin', 'vendor', 'management', 'operations', 'finance'));

-- SECURITY DEFINER so a vendor can clear their OWN must_change_password flag
-- without needing a general UPDATE grant on profiles (which stays
-- service_role/admin-only otherwise -- see the comment below the profiles
-- RLS policy). Called from SetNewPasswordForm.vue right after
-- supabase.auth.updateUser({password}) succeeds, whether that happened via
-- the forced first-login change or the "forgot password" email-link flow --
-- either way, the vendor just set a real password of their own.
create or replace function public.mark_password_changed()
returns void
language sql
security definer
set search_path = public
as $$
  update public.profiles set must_change_password = false where id = auth.uid();
$$;
grant execute on function public.mark_password_changed() to authenticated;

-- ---------------------------------------------------------------------
-- is_admin(): SECURITY DEFINER so it can check profiles.role without
-- re-triggering profiles' own RLS policy (querying a table from inside its
-- own policy causes "infinite recursion detected in policy" in Postgres).
-- ---------------------------------------------------------------------
create or replace function public.is_admin()
returns boolean
language sql
security definer
set search_path = public
stable
as $$
  select exists (
    select 1 from public.profiles
    where id = auth.uid() and role = 'admin'
  );
$$;

-- ---------------------------------------------------------------------
-- is_internal_staff(): true for every UC-employee role (admin, management,
-- operations, finance) — none of these are scoped to a single vendor_code,
-- so every RLS policy that used to say "is_admin() or own vendor_code" now
-- says "is_internal_staff() or own vendor_code" instead, letting all four
-- see across every vendor. is_admin() above stays narrowly 'admin' only —
-- nothing at the RLS layer currently needs that narrower check (which of
-- these four roles can CREATE new logins, and which pages each one sees,
-- are both enforced elsewhere: admin-create-vendor/admin-manage-team for
-- the former, AdminApp.vue for the latter).
-- ---------------------------------------------------------------------
create or replace function public.is_internal_staff()
returns boolean
language sql
security definer
set search_path = public
stable
as $$
  select exists (
    select 1 from public.profiles
    where id = auth.uid() and role in ('admin', 'management', 'operations', 'finance')
  );
$$;

alter table public.profiles enable row level security;

drop policy if exists profiles_select on public.profiles;
create policy profiles_select on public.profiles
  for select
  using (id = auth.uid() or public.is_internal_staff());

-- No insert/update/delete policy for anon/authenticated on purpose: vendor
-- accounts are created only via the admin Edge Function, which uses the
-- service_role key and so bypasses RLS entirely.

-- ---------------------------------------------------------------------
-- purchase_orders
-- ---------------------------------------------------------------------
create table if not exists public.purchase_orders (
  po_code text primary key,
  facility text not null,
  vendor_code text not null,
  vendor_name text,          -- Uniware masks this in its API, so the sync
                              -- script fills it in from its own known
                              -- vendor_code -> vendor_name mapping instead.
  status text,
  created_at timestamptz,
  total_amount numeric,
  qty_ordered numeric,
  qty_received numeric,
  qty_pending numeric,
  qty_rejected numeric,
  num_items integer,
  updated_at timestamptz not null default now()
);

-- purchase_orders already existed before vendor_name was added, so
-- "create table if not exists" above won't retroactively add the column
-- on an already-deployed database -- this does, and is a no-op if it's
-- already there.
alter table public.purchase_orders add column if not exists vendor_name text;

-- PO-level payment status, synced from the same payout file as
-- po_invoice_uploads.payment_status (see scripts/sync_payment_status_manual.py)
-- -- but matched by po_code (the payout file's "Poms Number" column)
-- directly, not by an AI-extracted invoice number off an uploaded PDF.
--
-- Why this needs to exist separately from po_invoice_uploads.payment_status:
-- that column can only ever be set on a row that exists, and a row only
-- exists once a vendor uploads an invoice copy. A PO Finance has already
-- booked or paid, with NO invoice ever uploaded through the portal (measured
-- 2026-09-30: 6 of GELTRON's 11 POs, all fully received, zero uploads), had
-- no way to show anything but a bare "needs invoice" -- indistinguishable
-- from a PO nobody has done anything about. Same null-is-not-pending
-- discipline as po_invoice_uploads.payment_status: null means no payout
-- record has matched this PO yet, not "confirmed unpaid".
alter table public.purchase_orders add column if not exists payment_status text
  check (payment_status is null or payment_status in ('pending', 'paid'));
alter table public.purchase_orders add column if not exists payment_date date;
alter table public.purchase_orders add column if not exists payment_ref text;
alter table public.purchase_orders add column if not exists payment_synced_at timestamptz;

create index if not exists purchase_orders_payment_status_idx on public.purchase_orders(payment_status);
create index if not exists purchase_orders_vendor_code_idx on public.purchase_orders(vendor_code);

alter table public.purchase_orders enable row level security;

drop policy if exists purchase_orders_select on public.purchase_orders;
create policy purchase_orders_select on public.purchase_orders
  for select
  using (
    public.is_internal_staff()
    or vendor_code = (select p.vendor_code from public.profiles p where p.id = auth.uid())
  );

-- ---------------------------------------------------------------------
-- grns
-- ---------------------------------------------------------------------
create table if not exists public.grns (
  grn_code text primary key,
  po_code text not null references public.purchase_orders(po_code) on delete cascade,
  vendor_code text not null,  -- denormalized from the parent PO, for a join-free RLS check
  status text,
  created_at timestamptz,
  vendor_invoice_number text,
  vendor_invoice_date date,
  total_received_amount numeric,
  total_rejected_amount numeric,
  updated_at timestamptz not null default now()
);

create index if not exists grns_po_code_idx on public.grns(po_code);
create index if not exists grns_vendor_code_idx on public.grns(vendor_code);

alter table public.grns enable row level security;

drop policy if exists grns_select on public.grns;
create policy grns_select on public.grns
  for select
  using (
    public.is_internal_staff()
    or vendor_code = (select p.vendor_code from public.profiles p where p.id = auth.uid())
  );

-- ---------------------------------------------------------------------
-- po_items — one row per SKU line item on a PO. Powers the "SKU Level
-- Data" section (clicking a PO in PO Tracking filters this by po_code).
-- ---------------------------------------------------------------------
create table if not exists public.po_items (
  id bigint generated always as identity primary key,
  po_code text not null references public.purchase_orders(po_code) on delete cascade,
  vendor_code text not null,  -- denormalized from the parent PO, for a join-free RLS check
  item_sku text not null,
  item_name text,
  quantity numeric,
  received_quantity numeric,
  pending_quantity numeric,
  rejected_quantity numeric,
  unit_price numeric,
  max_retail_price numeric,
  subtotal numeric,
  total numeric,
  updated_at timestamptz not null default now(),
  unique (po_code, item_sku)
);

-- po_items already existed before the Dispatch Planning columns were
-- added, so "create table if not exists" above won't retroactively add
-- them on an already-deployed database -- these do, and are a no-op if
-- already there. Vendor-entered, per SKU: see the "Dispatch Planning"
-- feature (PoDetailModal.vue's new input columns, DispatchPlanningTable.vue,
-- scripts/send_po_emails.py's reminder logic).
alter table public.po_items add column if not exists estimated_dispatch_date date;
alter table public.po_items add column if not exists estimated_dispatch_qty numeric;

create index if not exists po_items_po_code_idx on public.po_items(po_code);
create index if not exists po_items_vendor_code_idx on public.po_items(vendor_code);

alter table public.po_items enable row level security;

drop policy if exists po_items_select on public.po_items;
create policy po_items_select on public.po_items
  for select
  using (
    public.is_internal_staff()
    or vendor_code = (select p.vendor_code from public.profiles p where p.id = auth.uid())
  );

-- Dispatch Planning write path: a vendor (own vendor_code) or any
-- internal-staff login can update po_items -- but a column-level GRANT
-- (layered under RLS, which only controls ROWS) restricts what they can
-- actually touch to just the two estimate columns, so this can never be
-- used to edit quantity/pricing/etc even if a buggy or malicious client
-- included those fields in its update payload.
grant update (estimated_dispatch_date, estimated_dispatch_qty) on public.po_items to authenticated;

drop policy if exists po_items_update_dispatch on public.po_items;
create policy po_items_update_dispatch on public.po_items
  for update
  using (
    public.is_internal_staff()
    or vendor_code = (select p.vendor_code from public.profiles p where p.id = auth.uid())
  )
  with check (
    public.is_internal_staff()
    or vendor_code = (select p.vendor_code from public.profiles p where p.id = auth.uid())
  );

-- ---------------------------------------------------------------------
-- po_email_events — outbox + audit log for the Dispatch Planning email
-- automation (see scripts/send_po_emails.py). Three kinds of row:
--   - 'new_po'        -- queued automatically by the trigger below, exactly
--     once per genuinely NEW purchase order (never on a resync update of
--     an existing one -- see queue_new_po_email()'s AFTER INSERT trigger).
--     item_sku is null -- applies to the whole PO. sent_at is null until
--     send_po_emails.py actually sends it.
--   - 'next_dispatch' -- queued by confirm_dispatched() below when
--     Operations confirms a SKU's estimated dispatch and that SKU still
--     has pending_quantity > 0 -- tells the vendor to provide a fresh
--     estimate for the remaining balance. item_sku is set (unlike
--     'new_po', this is SKU-specific, since a PO can have some SKUs fully
--     dispatched and others still pending at different times).
--   - 'reminder'      -- inserted directly by send_po_emails.py itself (no
--     trigger), one per PO per calendar day (IST) it sends a reminder --
--     used both as the audit log and as that script's own "already
--     reminded today" dedup check.
-- 'new_po' and 'next_dispatch' both anchor send_po_emails.py's 7-day-then-
-- daily reminder cascade for the SKU(s) they cover -- see that script's
-- process_reminders() for how a SKU's EFFECTIVE anchor is whichever of the
-- two is more recent (the PO-level 'new_po', or that SKU's own later
-- 'next_dispatch' if one exists).
-- Nobody but service_role (the trigger and confirm_dispatched() both run
-- SECURITY DEFINER; the script itself uses the service_role key) ever
-- writes this -- internal staff can only read it, for visibility into
-- what's been sent.
-- ---------------------------------------------------------------------
create table if not exists public.po_email_events (
  id bigint generated always as identity primary key,
  po_code text not null references public.purchase_orders(po_code) on delete cascade,
  vendor_code text not null,
  event_type text not null check (event_type in ('new_po', 'next_dispatch', 'reminder')),
  item_sku text,  -- set for 'next_dispatch' (SKU-specific); null for 'new_po'/'reminder' (whole-PO)
  queued_at timestamptz not null default now(),
  sent_at timestamptz,
  error text
);

-- po_email_events already existed before item_sku was added (the
-- 'next_dispatch' event type), so "create table if not exists" above
-- won't retroactively add it on an already-deployed database -- this
-- does, and is a no-op if already there.
alter table public.po_email_events add column if not exists item_sku text;

-- Same reason -- the CHECK constraint originally only allowed
-- ('new_po', 'reminder'); widen it for an already-deployed database the
-- same way profiles_role_check was widened above.
alter table public.po_email_events drop constraint if exists po_email_events_event_type_check;
alter table public.po_email_events add constraint po_email_events_event_type_check
  check (event_type in ('new_po', 'next_dispatch', 'reminder'));

create index if not exists po_email_events_po_code_idx on public.po_email_events(po_code);
create index if not exists po_email_events_pending_idx on public.po_email_events(event_type, sent_at);

alter table public.po_email_events enable row level security;

drop policy if exists po_email_events_select on public.po_email_events;
create policy po_email_events_select on public.po_email_events
  for select
  using (public.is_internal_staff());  -- vendors never see this -- it's an internal audit log, not a feature

-- SECURITY DEFINER so this can insert regardless of who/what triggered the
-- underlying purchase_orders write (normally service_role via the Uniware
-- sync, which bypasses RLS anyway, but this makes the trigger's own insert
-- unconditional rather than depending on the inserting role's own grants).
create or replace function public.queue_new_po_email()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  -- Only queue a notification for a PO actually created recently -- without
  -- this, backfilling a brand-new vendor's entire multi-week PO history
  -- (a real, expected code path -- see sync_to_supabase.py's needs_backfill)
  -- would fire one "new PO" email per historical PO all at once. 4 days
  -- matches that same script's own RECENT_WINDOW_DAYS for the same reason.
  if new.created_at is not null and new.created_at >= now() - interval '4 days' then
    insert into public.po_email_events (po_code, vendor_code, event_type)
    values (new.po_code, new.vendor_code, 'new_po');
  end if;
  return new;
end;
$$;

drop trigger if exists trg_queue_new_po_email on public.purchase_orders;
create trigger trg_queue_new_po_email
  after insert on public.purchase_orders
  for each row
  execute function public.queue_new_po_email();

-- ---------------------------------------------------------------------
-- po_item_shipments — one row per CONFIRMED dispatch (every "Dispatched"
-- click on a Dispatch Planning row), regardless of whether that SKU still
-- has a balance pending afterward. This is deliberately a log, not a
-- single overwritten field on po_items, since one SKU can be dispatched in
-- several partial batches over its lifecycle (see confirm_dispatched()'s
-- reset-for-the-remaining-balance behavior) -- each batch is its own
-- shipment with its own AWB. This is also the intended anchor for the
-- planned AWB-tracking integration (checking live status/ETA per
-- shipment) -- not built yet, but this table is where that would read
-- its AWB list from.
-- ---------------------------------------------------------------------
create table if not exists public.po_item_shipments (
  id bigint generated always as identity primary key,
  po_code text not null references public.purchase_orders(po_code) on delete cascade,
  item_sku text not null,
  vendor_code text not null,  -- denormalized, for a join-free RLS check
  awb_number text not null,
  dispatched_qty numeric,   -- the estimated_dispatch_qty in effect at confirmation time
  dispatched_date date,     -- the estimated_dispatch_date in effect at confirmation time
  confirmed_by text,        -- display name of whoever clicked "Dispatched"
  confirmed_at timestamptz not null default now()
);

create index if not exists po_item_shipments_po_code_idx on public.po_item_shipments(po_code);
create index if not exists po_item_shipments_awb_idx on public.po_item_shipments(awb_number);

-- po_item_shipments already existed before DTDC support -- these two
-- statements retroactively add the courier column on an already-deployed
-- database (no-op if already there). 'bluedart' | 'dtdc' | 'letstransport', which tracking
-- API owns this AWB -- the default backfills the Bluedart-only rows
-- created before DTDC existed; every new row sets it explicitly
-- (Dispatch Planning's courier dropdown -- see confirm_dispatched()).
alter table public.po_item_shipments add column if not exists courier text not null default 'bluedart';
create index if not exists po_item_shipments_courier_idx on public.po_item_shipments(courier);

alter table public.po_item_shipments enable row level security;

drop policy if exists po_item_shipments_select on public.po_item_shipments;
create policy po_item_shipments_select on public.po_item_shipments
  for select
  using (
    public.is_internal_staff()
    or vendor_code = (select p.vendor_code from public.profiles p where p.id = auth.uid())
  );
-- No insert/update/delete policy for authenticated -- only
-- confirm_dispatched() (SECURITY DEFINER) below ever writes this.

-- ---------------------------------------------------------------------
-- shipment_tracking -- live courier status per AWB, one row per unique
-- (courier, awb_number) pair (NOT per po_item_shipments row -- several
-- SKUs dispatched together under one physical package share one AWB, so
-- this stays a separate table keyed by awb rather than columns bolted
-- onto po_item_shipments). Keyed on (courier, awb_number) together, not
-- awb_number alone, since AWB numbers are only unique within one
-- courier's own numbering -- two different couriers could in principle
-- issue the same number. vendor_code is denormalized here too, same
-- join-free-RLS-check reason as po_item_shipments.vendor_code above.
--
-- Populated by scripts/sync_bluedart_tracking.py (Bluedart's legacy
-- Track & Trace API, LoginID + LicenceKey auth) and
-- scripts/sync_dtdc_tracking.py (DTDC's tracking API) on a schedule via
-- GitHub Actions -- never written from the browser, so there's no
-- insert/update policy for authenticated. status_type/status_text/raw are
-- deliberately generic (each courier has its own status-code vocabulary
-- and response shape) -- see BluedartStatusChip.vue/DtdcStatusChip.vue on
-- the frontend for how each courier's own codes get a friendly label.
-- ---------------------------------------------------------------------
create table if not exists public.shipment_tracking (
  awb_number text not null,
  courier text not null default 'bluedart',  -- 'bluedart' | 'dtdc' | 'letstransport'
  vendor_code text,
  status_type text,          -- the courier's own raw status code
  status_text text,          -- human-readable status, e.g. "In Transit. Await delivery information"
  origin text,
  destination text,
  expected_delivery_date date,
  last_scan_text text,
  last_scan_location text,
  last_scan_at timestamptz,
  raw jsonb,                 -- full parsed courier response, for fields not modeled above
  updated_at timestamptz not null default now(),
  primary key (courier, awb_number)
);

create index if not exists shipment_tracking_vendor_code_idx on public.shipment_tracking(vendor_code);

-- shipment_tracking already existed as a Bluedart-only table (primary key
-- on awb_number alone) before DTDC support -- these retroactively widen
-- it on an already-deployed database (no-op on a fresh install, where the
-- create table above already has the right shape).
alter table public.shipment_tracking add column if not exists courier text not null default 'bluedart';
alter table public.shipment_tracking drop constraint if exists shipment_tracking_pkey;
alter table public.shipment_tracking add primary key (courier, awb_number);

alter table public.shipment_tracking enable row level security;

drop policy if exists shipment_tracking_select on public.shipment_tracking;
create policy shipment_tracking_select on public.shipment_tracking
  for select
  using (
    public.is_internal_staff()
    or vendor_code = (select p.vendor_code from public.profiles p where p.id = auth.uid())
  );
-- No insert/update/delete policy for authenticated -- only
-- scripts/sync_bluedart_tracking.py (service_role key) ever writes this.

-- ---------------------------------------------------------------------
-- confirm_dispatched(po_code, item_sku, awb_number, courier): called from
-- Dispatch Planning's "Dispatched" button (internal staff only) when
-- Operations confirms a SKU's estimated dispatch actually went out.
-- awb_number is mandatory (Kalrav's explicit spec) -- rejected server-side
-- too, not just in the UI, since RLS/grants alone can't enforce a
-- required-field rule on an RPC call. courier is mandatory too, once
-- DTDC joined Bluedart as a second tracked courier (Kalrav's call: an
-- explicit dropdown in the UI, not guessed from the AWB's format) --
-- it's what tells scripts/sync_bluedart_tracking.py /
-- sync_dtdc_tracking.py which AWBs are theirs to poll.
--
-- Always logs the shipment (po_item_shipments above) first, then:
--   - If that SKU still has pending_quantity > 0 (Uniware's own synced
--     figure -- not something this feature tracks itself): clears its
--     estimated_dispatch_date/qty back to null (so it drops off Dispatch
--     Planning and the PO popup asks for a fresh estimate) and queues a
--     'next_dispatch' email telling the vendor to provide one for the
--     remaining balance.
--   - If pending_quantity is already 0: does nothing further here -- the
--     SKU is fully dispatched, and PoDetailModal.vue's own pending<=0
--     check independently blocks further input on it, so there's nothing
--     left to reset or notify about.
--
-- SECURITY DEFINER so it can write po_items/po_email_events/
-- po_item_shipments regardless of the caller's own grants (mirrors
-- queue_new_po_email() above) -- the is_internal_staff() check inside is
-- what actually gates who can call this meaningfully, since RLS can't
-- gate an RPC call itself.
-- ---------------------------------------------------------------------
drop function if exists public.confirm_dispatched(text, text);
drop function if exists public.confirm_dispatched(text, text, text);

create or replace function public.confirm_dispatched(p_po_code text, p_item_sku text, p_awb_number text, p_courier text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_vendor_code text;
  v_pending numeric;
  v_qty numeric;
  v_date date;
  v_by text;
begin
  if not public.is_internal_staff() then
    raise exception 'Internal staff access required';
  end if;

  if p_awb_number is null or length(trim(p_awb_number)) = 0 then
    raise exception 'AWB/Tracking ID is required';
  end if;

  if p_courier not in ('bluedart', 'dtdc', 'letstransport') then
    raise exception 'courier must be one of: bluedart, dtdc, letstransport';
  end if;

  select vendor_code, pending_quantity, estimated_dispatch_qty, estimated_dispatch_date
    into v_vendor_code, v_pending, v_qty, v_date
  from public.po_items
  where po_code = p_po_code and item_sku = p_item_sku;

  if v_vendor_code is null then
    raise exception 'PO item not found: % / %', p_po_code, p_item_sku;
  end if;

  select coalesce(vendor_name, email) into v_by from public.profiles where id = auth.uid();

  insert into public.po_item_shipments (po_code, item_sku, vendor_code, awb_number, courier, dispatched_qty, dispatched_date, confirmed_by)
  values (p_po_code, p_item_sku, v_vendor_code, trim(p_awb_number), p_courier, v_qty, v_date, v_by);

  if coalesce(v_pending, 0) > 0 then
    update public.po_items
    set estimated_dispatch_date = null, estimated_dispatch_qty = null
    where po_code = p_po_code and item_sku = p_item_sku;

    insert into public.po_email_events (po_code, vendor_code, event_type, item_sku)
    values (p_po_code, v_vendor_code, 'next_dispatch', p_item_sku);
  end if;
end;
$$;

grant execute on function public.confirm_dispatched(text, text, text, text) to authenticated;

-- ---------------------------------------------------------------------
-- manual_confirm_dispatch(po_code, item_sku, awb_number, courier,
-- dispatched_qty, dispatched_date): the OTHER way a shipment gets logged
-- -- for when a vendor never gave an estimate at all (no "Awaiting
-- dispatch" row ever appeared for this SKU) but the dispatch actually
-- happened anyway and Ops needs to record it after the fact. Called from
-- Dispatch Planning's "+ Manual Dispatch" button (internal staff only,
-- ManualDispatchModal.vue): Ops types a PO code, sees every SKU on it
-- that's still pending, and enters the real quantity + AWB/courier
-- actually dispatched for whichever of those they're recording now.
--
-- Unlike confirm_dispatched(), the quantity and date are supplied
-- directly rather than read off po_items' vendor-entered estimate
-- (there may never have been one) -- validated against the SKU's real
-- pending_quantity server-side so this can't silently over-log a
-- shipment. Same downstream behavior otherwise: if a balance remains
-- pending after this entry, clears any stale estimate and queues a
-- 'next_dispatch' email so the vendor is asked for one on the
-- remainder, exactly like the normal flow.
--
-- SECURITY DEFINER for the same reason as confirm_dispatched() --
-- is_internal_staff() inside is what actually gates this, since RLS
-- can't gate an RPC call.
-- ---------------------------------------------------------------------
create or replace function public.manual_confirm_dispatch(
  p_po_code text, p_item_sku text, p_awb_number text, p_courier text,
  p_dispatched_qty numeric, p_dispatched_date date
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_vendor_code text;
  v_pending numeric;
  v_by text;
begin
  if not public.is_internal_staff() then
    raise exception 'Internal staff access required';
  end if;

  if p_awb_number is null or length(trim(p_awb_number)) = 0 then
    raise exception 'AWB/Tracking ID is required';
  end if;

  if p_courier not in ('bluedart', 'dtdc', 'letstransport') then
    raise exception 'courier must be one of: bluedart, dtdc, letstransport';
  end if;

  if p_dispatched_qty is null or p_dispatched_qty <= 0 then
    raise exception 'Dispatched quantity must be greater than zero';
  end if;

  if p_dispatched_date is null then
    raise exception 'Dispatched date is required';
  end if;

  select vendor_code, pending_quantity into v_vendor_code, v_pending
  from public.po_items
  where po_code = p_po_code and item_sku = p_item_sku;

  if v_vendor_code is null then
    raise exception 'PO item not found: % / %', p_po_code, p_item_sku;
  end if;

  if p_dispatched_qty > coalesce(v_pending, 0) then
    raise exception 'Dispatched quantity (%) exceeds pending quantity (%)', p_dispatched_qty, coalesce(v_pending, 0);
  end if;

  select coalesce(vendor_name, email) into v_by from public.profiles where id = auth.uid();

  insert into public.po_item_shipments (po_code, item_sku, vendor_code, awb_number, courier, dispatched_qty, dispatched_date, confirmed_by)
  values (p_po_code, p_item_sku, v_vendor_code, trim(p_awb_number), p_courier, p_dispatched_qty, p_dispatched_date, v_by);

  if p_dispatched_qty < coalesce(v_pending, 0) then
    update public.po_items
    set estimated_dispatch_date = null, estimated_dispatch_qty = null
    where po_code = p_po_code and item_sku = p_item_sku;

    insert into public.po_email_events (po_code, vendor_code, event_type, item_sku)
    values (p_po_code, v_vendor_code, 'next_dispatch', p_item_sku);
  end if;
end;
$$;

grant execute on function public.manual_confirm_dispatch(text, text, text, text, numeric, date) to authenticated;

-- ---------------------------------------------------------------------
-- grn_items — one row per SKU line item on a GRN. Same purpose as
-- po_items, for the receipt side of the SKU-level breakdown.
-- ---------------------------------------------------------------------
create table if not exists public.grn_items (
  id bigint generated always as identity primary key,
  grn_code text not null references public.grns(grn_code) on delete cascade,
  po_code text not null references public.purchase_orders(po_code) on delete cascade,
  vendor_code text not null,  -- denormalized, for a join-free RLS check
  item_sku text not null,
  item_name text,
  quantity numeric,           -- received quantity for this SKU on this GRN
  rejected_quantity numeric,
  unit_price numeric,
  updated_at timestamptz not null default now(),
  unique (grn_code, item_sku)
);

create index if not exists grn_items_grn_code_idx on public.grn_items(grn_code);
create index if not exists grn_items_po_code_idx on public.grn_items(po_code);
create index if not exists grn_items_vendor_code_idx on public.grn_items(vendor_code);

alter table public.grn_items enable row level security;

drop policy if exists grn_items_select on public.grn_items;
create policy grn_items_select on public.grn_items
  for select
  using (
    public.is_internal_staff()
    or vendor_code = (select p.vendor_code from public.profiles p where p.id = auth.uid())
  );

-- ---------------------------------------------------------------------
-- po_item_dispatch_changes — audit log of every CHANGE (never the first
-- entry) to a po_items row's estimated_dispatch_date/qty. PoDetailModal.vue
-- requires a mandatory reason + explicit confirmation before overwriting an
-- already-set value (Kalrav's explicit spec), and this is where that
-- reason gets recorded -- one row per confirmed change, old + new values
-- both captured so the full history is reconstructable without needing
-- po_items' own (overwritten) values.
-- ---------------------------------------------------------------------
create table if not exists public.po_item_dispatch_changes (
  id bigint generated always as identity primary key,
  po_code text not null references public.purchase_orders(po_code) on delete cascade,
  item_sku text not null,
  vendor_code text not null,  -- denormalized, for a join-free RLS check
  changed_by text,            -- display name of whoever made the change (uploaderLabel)
  old_estimated_dispatch_date date,
  old_estimated_dispatch_qty numeric,
  new_estimated_dispatch_date date,
  new_estimated_dispatch_qty numeric,
  reason text not null,
  changed_at timestamptz not null default now()
);

create index if not exists po_item_dispatch_changes_po_code_idx on public.po_item_dispatch_changes(po_code);

alter table public.po_item_dispatch_changes enable row level security;

drop policy if exists po_item_dispatch_changes_select on public.po_item_dispatch_changes;
create policy po_item_dispatch_changes_select on public.po_item_dispatch_changes
  for select
  using (
    public.is_internal_staff()
    or vendor_code = (select p.vendor_code from public.profiles p where p.id = auth.uid())
  );

drop policy if exists po_item_dispatch_changes_insert on public.po_item_dispatch_changes;
create policy po_item_dispatch_changes_insert on public.po_item_dispatch_changes
  for insert
  with check (
    public.is_internal_staff()
    or vendor_code = (select p.vendor_code from public.profiles p where p.id = auth.uid())
  );

-- ---------------------------------------------------------------------
-- po_invoice_uploads — vendor-uploaded invoice copy files (dispatch
-- documentation), distinct from grns.vendor_invoice_number (a Uniware
-- GRN's own invoice number/date, separate from any file). Multiple rows
-- per PO are expected -- dispatches happen in batches, one invoice each.
-- The actual file bytes live in Storage bucket "po-invoices"; this table
-- is just the metadata + access-control record for those files.
-- ---------------------------------------------------------------------
create table if not exists public.po_invoice_uploads (
  id bigint generated always as identity primary key,
  po_code text not null references public.purchase_orders(po_code) on delete cascade,
  vendor_code text not null,  -- denormalized from the parent PO, for a join-free RLS check
  storage_path text not null unique,  -- "<vendor_code>/<po_code>/<timestamp>-<filename>" in po-invoices
  file_name text not null,
  file_size bigint,
  uploaded_by uuid references auth.users(id) on delete set null,
  uploaded_by_name text,  -- denormalized display name (profiles.vendor_name/email at
                          -- upload time) so the UI can show "who" without an RLS-gated
                          -- join back to profiles (see useInvoiceUploads.js)
  created_at timestamptz not null default now(),
  -- AI match-check result (see the check-invoice-match Edge Function) --
  -- only that function ever writes these (via service_role), never RLS.
  match_status text not null default 'pending'
    check (match_status in ('pending', 'matched', 'mismatch', 'needs_review', 'error')),
  match_summary text,
  match_details jsonb,
  checked_at timestamptz
);

-- po_invoice_uploads already existed before the match-check columns were
-- added, so "create table if not exists" above won't retroactively add
-- them on an already-deployed database -- these do, and are a no-op if
-- already there.
alter table public.po_invoice_uploads add column if not exists match_status text not null default 'pending'
  check (match_status in ('pending', 'matched', 'mismatch', 'needs_review', 'error'));
alter table public.po_invoice_uploads add column if not exists match_summary text;
alter table public.po_invoice_uploads add column if not exists match_details jsonb;
alter table public.po_invoice_uploads add column if not exists checked_at timestamptz;
alter table public.po_invoice_uploads add column if not exists uploaded_by_name text;

-- Payment status, synced from Jarvis (Native payment details). Written
-- ONLY by the sync job via service_role -- deliberately no INSERT/UPDATE
-- policy for authenticated below, same discipline as purchase_orders/grns:
-- this is reported state from a system of record, never something a vendor
-- or an internal user edits by hand in the portal.
--
-- payment_status is NULLABLE on purpose, and null is NOT 'pending'. Null
-- means no payment record has synced for this invoice yet; 'pending' is a
-- positive statement from Jarvis that it's unpaid. The UI keeps those
-- visually distinct (see paymentStatusLabel() in frontend/src/format.js) so
-- an invoice the sync has never seen is never shown as a confirmed unpaid
-- one. Every row is null until the sync exists, which is exactly how the
-- dashboard already read before this column was added.
alter table public.po_invoice_uploads add column if not exists payment_status text
  check (payment_status is null or payment_status in ('pending', 'paid'));
alter table public.po_invoice_uploads add column if not exists payment_date date;
alter table public.po_invoice_uploads add column if not exists payment_ref text;   -- UTR / payment id as Jarvis reports it
alter table public.po_invoice_uploads add column if not exists payment_synced_at timestamptz;

create index if not exists po_invoice_uploads_payment_status_idx
  on public.po_invoice_uploads(payment_status);

-- Credit note upload -- for the case where reconciliation (match_status =
-- 'mismatch': Short/Excess GRN, PO/invoice number mismatch, exceeds PO)
-- means Finance can't process payment as-is. The Payment Dashboard asks
-- the vendor (or an internal user, on their behalf) to upload a credit
-- note PDF for that invoice instead of showing a payment status -- see
-- effectivePaymentStatus() in frontend/src/format.js. One credit note per
-- upload row, same "just add columns to the row it's about" pattern as
-- payment_status above rather than a separate table, since it's 1:1 with
-- the invoice upload it corrects.
alter table public.po_invoice_uploads add column if not exists credit_note_storage_path text;
alter table public.po_invoice_uploads add column if not exists credit_note_file_name text;
alter table public.po_invoice_uploads add column if not exists credit_note_file_size bigint;
alter table public.po_invoice_uploads add column if not exists credit_note_uploaded_by uuid references auth.users(id) on delete set null;
alter table public.po_invoice_uploads add column if not exists credit_note_uploaded_by_name text;
alter table public.po_invoice_uploads add column if not exists credit_note_uploaded_at timestamptz;

-- Column-level grant (layered under RLS below, which only controls ROWS)
-- restricts this to just the credit-note columns -- same pattern as
-- po_items' Dispatch Planning grant, so this can never be used to edit
-- payment_status/match_status/etc even if a buggy or malicious client
-- included those fields in its update payload. po_invoice_uploads had no
-- update policy at all before this -- vendors only ever inserted/deleted
-- their own uploads -- so this is the first one.
grant update (
  credit_note_storage_path, credit_note_file_name, credit_note_file_size,
  credit_note_uploaded_by, credit_note_uploaded_by_name, credit_note_uploaded_at
) on public.po_invoice_uploads to authenticated;

drop policy if exists po_invoice_uploads_update_credit_note on public.po_invoice_uploads;
create policy po_invoice_uploads_update_credit_note on public.po_invoice_uploads
  for update
  using (
    public.is_internal_staff()
    or vendor_code = (select p.vendor_code from public.profiles p where p.id = auth.uid())
  )
  with check (
    public.is_internal_staff()
    or vendor_code = (select p.vendor_code from public.profiles p where p.id = auth.uid())
  );

-- Superseded by the payment_* columns above. The Jarvis invoice-status
-- sync idea (querying ORACLE_STATUS) was tried and then dropped entirely --
-- nothing writes to these anymore, so dropping is a no-op on data. Kept as
-- explicit drops rather than deleted from this file so an already-applied
-- database converges on re-run, per this schema's idempotency contract.
alter table public.po_invoice_uploads drop column if exists oracle_status;
alter table public.po_invoice_uploads drop column if exists oracle_failure_remarks;
alter table public.po_invoice_uploads drop column if exists oracle_synced_at;

-- Finance's own "mark as booked" button on the Action Required page -- deliberately NOT the
-- same thing as payment_status above. payment_status is the payout file sync's reported
-- truth and is never written by hand; this is just Finance noting "I've entered this in
-- Oracle" for the gap before that file arrives, so the invoice can leave the Ready-to-book
-- queue immediately instead of waiting a week. The next payout sync is still authoritative --
-- once it sets payment_status, that's what the UI follows; this flag doesn't need clearing
-- for that to work and is harmless left behind. Clearing it (all three back to null) is the
-- "Undo" button for a mis-click.
alter table public.po_invoice_uploads add column if not exists finance_booked_at timestamptz;
alter table public.po_invoice_uploads add column if not exists finance_booked_by uuid references auth.users(id) on delete set null;
alter table public.po_invoice_uploads add column if not exists finance_booked_by_name text;

-- Column-scoped, same reasoning as the credit-note grant above: an update touching these
-- three columns can never also smuggle in a payment_status/match_status change. Internal
-- staff only (no vendor_code fallback) -- booking an invoice isn't a vendor action.
grant update (
  finance_booked_at, finance_booked_by, finance_booked_by_name
) on public.po_invoice_uploads to authenticated;

drop policy if exists po_invoice_uploads_update_finance_booked on public.po_invoice_uploads;
create policy po_invoice_uploads_update_finance_booked on public.po_invoice_uploads
  for update
  using ((select public.is_internal_staff()))
  with check (
    (select public.is_internal_staff())
    and (finance_booked_by is null or finance_booked_by = (select auth.uid()))
  );

create index if not exists po_invoice_uploads_po_code_idx on public.po_invoice_uploads(po_code);
create index if not exists po_invoice_uploads_vendor_code_idx on public.po_invoice_uploads(vendor_code);

alter table public.po_invoice_uploads enable row level security;

drop policy if exists po_invoice_uploads_select on public.po_invoice_uploads;
create policy po_invoice_uploads_select on public.po_invoice_uploads
  for select
  using (
    public.is_internal_staff()
    or vendor_code = (select p.vendor_code from public.profiles p where p.id = auth.uid())
  );

-- A vendor can only insert rows tagged with their own vendor_code, and
-- only against a PO that actually belongs to that same vendor_code --
-- so this can't be used to attach an invoice file to someone else's PO.
-- An admin can insert on behalf of any vendor (same PO/vendor_code
-- consistency check still applies -- just not restricted to their own).
drop policy if exists po_invoice_uploads_insert on public.po_invoice_uploads;
create policy po_invoice_uploads_insert on public.po_invoice_uploads
  for insert
  with check (
    exists (
      select 1 from public.purchase_orders po
      where po.po_code = po_invoice_uploads.po_code and po.vendor_code = po_invoice_uploads.vendor_code
    )
    and (
      public.is_internal_staff()
      or vendor_code = (select p.vendor_code from public.profiles p where p.id = auth.uid())
    )
  );

-- Either the vendor who uploaded it (fixing a mistake) or an admin
-- (cleaning up a wrong/duplicate file) can remove a row.
drop policy if exists po_invoice_uploads_delete on public.po_invoice_uploads;
create policy po_invoice_uploads_delete on public.po_invoice_uploads
  for delete
  using (uploaded_by = auth.uid() or public.is_internal_staff());

-- ---------------------------------------------------------------------
-- Storage bucket "po-invoices" — private (not public), PDF-only; every
-- read/write goes through the RLS policies below, keyed off the path's
-- first folder segment (the vendor_code). Safe to re-run: on conflict
-- updates the size/type limits in place rather than erroring.
-- ---------------------------------------------------------------------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values (
  'po-invoices', 'po-invoices', false, 15728640,
  array['application/pdf']
)
on conflict (id) do update set
  public = excluded.public,
  file_size_limit = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists po_invoices_insert on storage.objects;
create policy po_invoices_insert on storage.objects
  for insert
  with check (
    bucket_id = 'po-invoices'
    and (
      public.is_internal_staff()
      or (storage.foldername(name))[1] = (select p.vendor_code from public.profiles p where p.id = auth.uid())
    )
  );

drop policy if exists po_invoices_select on storage.objects;
create policy po_invoices_select on storage.objects
  for select
  using (
    bucket_id = 'po-invoices'
    and (
      public.is_internal_staff()
      or (storage.foldername(name))[1] = (select p.vendor_code from public.profiles p where p.id = auth.uid())
    )
  );

drop policy if exists po_invoices_delete on storage.objects;
create policy po_invoices_delete on storage.objects
  for delete
  using (
    bucket_id = 'po-invoices'
    and (
      public.is_internal_staff()
      or (storage.foldername(name))[1] = (select p.vendor_code from public.profiles p where p.id = auth.uid())
    )
  );

-- ---------------------------------------------------------------------
-- Storage bucket "credit-notes" -- same private/PDF-only/path-scoped
-- pattern as "po-invoices" above, for the credit-note upload attached to
-- a mismatched po_invoice_uploads row (credit_note_storage_path etc.).
-- ---------------------------------------------------------------------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values (
  'credit-notes', 'credit-notes', false, 15728640,
  array['application/pdf']
)
on conflict (id) do update set
  public = excluded.public,
  file_size_limit = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists credit_notes_insert on storage.objects;
create policy credit_notes_insert on storage.objects
  for insert
  with check (
    bucket_id = 'credit-notes'
    and (
      public.is_internal_staff()
      or (storage.foldername(name))[1] = (select p.vendor_code from public.profiles p where p.id = auth.uid())
    )
  );

drop policy if exists credit_notes_select on storage.objects;
create policy credit_notes_select on storage.objects
  for select
  using (
    bucket_id = 'credit-notes'
    and (
      public.is_internal_staff()
      or (storage.foldername(name))[1] = (select p.vendor_code from public.profiles p where p.id = auth.uid())
    )
  );

drop policy if exists credit_notes_delete on storage.objects;
create policy credit_notes_delete on storage.objects
  for delete
  using (
    bucket_id = 'credit-notes'
    and (
      public.is_internal_staff()
      or (storage.foldername(name))[1] = (select p.vendor_code from public.profiles p where p.id = auth.uid())
    )
  );

-- ---------------------------------------------------------------------
-- mm_rate_card — Mid Mile "Effective Rate Card": one row per
-- Origin|Destination|Truck Size lane, synced from the "Native -
-- Commercials" Google Sheet's "Mid mile commercials" tab (see
-- scripts/sync_mm_rate_card.py — a manual, on-demand GitHub Actions
-- workflow_dispatch, run only when Kalrav says the commercials changed,
-- same convention the source spreadsheet's own weekly-refresh skill
-- already uses for this exact rate card). Read-only for the app --
-- only the sync script (service_role) ever writes it. Powers the
-- Rate Finder page's "cheapest vendor for this lane" lookup.
-- ---------------------------------------------------------------------
create table if not exists public.mm_rate_card (
  lane_key text primary key,     -- "ORIGIN|DESTINATION|TRUCK SIZE", uppercased -- lane
                                  -- matching must be case-insensitive (the source
                                  -- sheet has inconsistent casing; see
                                  -- reference/METHODOLOGY.md in the vendor-adherence
                                  -- skill for the exact prior bug this avoids)
  origin text not null,          -- original casing, for display
  destination text not null,
  truck_size text not null,
  vendor_rates jsonb not null default '{}'::jsonb,  -- {"Lets-Transport": 12000, "Ripplr": null, ...}
  cheapest_vendor text,           -- null if no vendor has quoted this lane at all
  cheapest_price numeric,
  synced_at timestamptz not null default now()
);

alter table public.mm_rate_card enable row level security;

drop policy if exists mm_rate_card_select on public.mm_rate_card;
create policy mm_rate_card_select on public.mm_rate_card
  for select
  using (public.is_internal_staff());  -- no vendor_code scoping -- vendors never see this

-- ---------------------------------------------------------------------
-- vendor_contacts — WhatsApp-reachable phone number per Mid Mile rate-card
-- vendor name (vendor_rates' keys in mm_rate_card above), used by Rate
-- Finder's "Send Intent" button. Deliberately a separate table from the
-- rate-card sync -- a contact number changes independently of pricing,
-- and this is maintained by hand from the admin console, not synced.
-- ---------------------------------------------------------------------
create table if not exists public.vendor_contacts (
  vendor_name text primary key,   -- must match a mm_rate_card.vendor_rates key exactly
  whatsapp_number text not null,  -- E.164, digits only, e.g. "919876543210"
  contact_name text,
  updated_at timestamptz not null default now()
);

alter table public.vendor_contacts enable row level security;

drop policy if exists vendor_contacts_select on public.vendor_contacts;
create policy vendor_contacts_select on public.vendor_contacts
  for select
  using (public.is_internal_staff());

-- No insert/update/delete policy for authenticated on either table above --
-- mm_rate_card is service_role-only (the sync script); vendor_contacts is
-- maintained via the admin-manage-vendor-contacts Edge Function, same
-- service_role-bypasses-RLS pattern as every other admin write path here.

-- ---------------------------------------------------------------------
-- Bootstrap: make yourself the first admin.
--
-- 1. In Supabase Dashboard → Authentication → Users → Add user, create your
--    own login (email + password). Copy the generated User UID.
-- 2. Run this, with your own UID and email substituted in:
--
--   insert into public.profiles (id, role, vendor_name, email)
--   values ('<your-user-uid>', 'admin', 'Kalrav (admin)', '<your-email>');
--
-- After that, your login can see every vendor's data, and only your login
-- (or another row you promote to role='admin') can invoke the admin Edge
-- Functions to create new vendor OR internal-staff (management/operations/
-- finance) logins.
--
-- Internal-staff logins (management/operations/finance) are never created
-- by hand like this -- once you have your first admin login, create those
-- from the "Manage Access" section of the admin console (visible to
-- 'admin' only). That same section's "Edit access" action can also
-- change any existing login's role afterward, INCLUDING promoting one to
-- 'admin' -- Kalrav's explicit call, reversing what used to be a SQL-only
-- restriction here. The safety property that actually matters is still
-- intact: only an existing admin can call that Edge Function
-- (admin-change-access) at all, and it refuses to let a caller change
-- their OWN access level, so a compromised lower-privilege login still
-- can never grant itself admin -- only a legitimate admin choosing to
-- grant it to someone else.
-- ---------------------------------------------------------------------

-- ---------------------------------------------------------------------
-- One-time backfill: rows synced before vendor_name existed on
-- purchase_orders have it null. New/updated rows get it automatically
-- from here on (the sync script sets it), so this only needs to run
-- once -- safe to leave in / re-run, it's a no-op once every row has it.
-- ---------------------------------------------------------------------
update public.purchase_orders
set vendor_name = 'LEXCRU WATER TECH PVT LTD'
where vendor_code = 'Vendor-156' and vendor_name is null;

-- =======================================================================
-- S&OP section — live replica of the /sop-master Claude Code dashboard's
-- 6 tabs (Inventory Overview, Sales: Plan vs Actual, Day-on-Day Sales,
-- Production Plan, PO Fulfillment, Channel Dispatch Plan), fed by scheduled
-- GitHub Actions Python scripts (scripts/sync_sop_*.py — same
-- service-account-JWT-into-Sheets-API pattern as sync_mm_rate_card.py, no
-- Uniware/Jarvis dependency anywhere) instead of a one-shot agent run.
--
-- Every table below is read-only for the app: is_internal_staff()-gated
-- SELECT only, no INSERT/UPDATE/DELETE policy for authenticated/anon —
-- writes are service_role-only via the sync scripts, same convention as
-- mm_rate_card above. Vendors never see any of this (no vendor_code
-- scoping needed — there's nothing vendor-specific in S&OP data).
--
-- Visibility (frontend concern, not RLS — see AdminApp.vue's canSeeSop):
-- admin / management / operations only, same roles as PO Tracking / SKU
-- Level Data. Finance and vendors excluded.
-- =======================================================================

-- ---------------------------------------------------------------------
-- sop_inventory_channel — Inventory Overview tab, channel x SKU matrix.
-- Synced from WH-Channel-SKU's "Current Inventory" tab by
-- scripts/sync_sop_inventory.py. 10 channel buckets (see
-- INVENTORY_CHANNEL_MAP in that script), 6 SKUs.
-- ---------------------------------------------------------------------
create table if not exists public.sop_inventory_channel (
  id bigserial primary key,
  channel text not null,
  sku text not null,
  qty numeric not null default 0,
  synced_at timestamptz not null default now(),
  unique (channel, sku)
);

alter table public.sop_inventory_channel enable row level security;

drop policy if exists sop_inventory_channel_select on public.sop_inventory_channel;
create policy sop_inventory_channel_select on public.sop_inventory_channel
  for select
  using (public.is_internal_staff());

-- ---------------------------------------------------------------------
-- sop_inventory_uc_warehouse — Inventory Overview tab, UC APP warehouse
-- view (on-hand from WH-Channel-SKU's "Current Inventory" tab's "UC App -
-- RO" block, per-city; in-transit from Copy Daily Input Anish's "Dispatch
-- Planning" tab's "Intransit Inventory" block). combined is a generated
-- column so the sync script only ever writes on_hand/in_transit.
-- ---------------------------------------------------------------------
create table if not exists public.sop_inventory_uc_warehouse (
  id bigserial primary key,
  warehouse text not null,
  sku text not null,
  on_hand numeric not null default 0,
  in_transit numeric not null default 0,
  combined numeric generated always as (on_hand + in_transit) stored,
  synced_at timestamptz not null default now(),
  unique (warehouse, sku)
);

alter table public.sop_inventory_uc_warehouse enable row level security;

drop policy if exists sop_inventory_uc_warehouse_select on public.sop_inventory_uc_warehouse;
create policy sop_inventory_uc_warehouse_select on public.sop_inventory_uc_warehouse
  for select
  using (public.is_internal_staff());

-- ---------------------------------------------------------------------
-- sop_channel_drr_doi — Inventory Overview tab, channel-level DRR/DOI health
-- view (replaces the old UC-warehouse-only on-hand/in-transit/combined
-- tables). DRR = trailing 10-day average from sop_daily_sales's
-- by_sku_uc/by_sku_amazon/by_sku_flipkart/by_sku_mt series; DOI = forward
-- walk against that channel's own "Expected Sale" daily-trackr series,
-- starting from sop_inventory_channel's on-hand. doi_flag mirrors
-- sop_dispatch_plan's projected_doi_flag sentinel for a walk that outruns
-- known data. Wholesale-replaced each run by scripts/sync_sop_inventory.py.
-- ---------------------------------------------------------------------
create table if not exists public.sop_channel_drr_doi (
  id bigserial primary key,
  channel text not null,
  sku text not null,
  drr numeric not null default 0,
  doi numeric,
  doi_flag text,
  synced_at timestamptz not null default now(),
  unique (channel, sku)
);

alter table public.sop_channel_drr_doi enable row level security;

drop policy if exists sop_channel_drr_doi_select on public.sop_channel_drr_doi;
create policy sop_channel_drr_doi_select on public.sop_channel_drr_doi
  for select
  using (public.is_internal_staff());

-- ---------------------------------------------------------------------
-- sop_uniware_inventory — raw per-facility x per-SKU on-hand, pulled straight
-- from Uniware's Inventory Snapshot export by scripts/sync_uniware_inventory.py.
--
-- This is the single source of on-hand truth for the whole S&OP section. The
-- derived tables below (sop_inventory_channel, sop_inventory_uc_warehouse,
-- sop_dark_store_inventory) and the dispatch-plan / PO-fulfillment syncs all
-- roll THIS up rather than each parsing the "Current Inventory" sheet with
-- their own slightly different rules, which is what used to let the same
-- warehouse show different stock on different tabs.
--
-- ~28 facilities x 6 SKUs, wholesale-replaced each run. facility is the Uniware
-- code (e.g. 'PB-UC-BLR', 'PB-UC-DEL-SHAHDARA'); sku is our display name.
-- synced_at is surfaced in the UI so a stalled Uniware sync is visible rather
-- than quietly serving yesterday's stock.
-- ---------------------------------------------------------------------
create table if not exists public.sop_uniware_inventory (
  id bigserial primary key,
  facility text not null,
  sku text not null,
  on_hand numeric not null default 0,
  synced_at timestamptz not null default now(),
  unique (facility, sku)
);

alter table public.sop_uniware_inventory enable row level security;

drop policy if exists sop_uniware_inventory_select on public.sop_uniware_inventory;
create policy sop_uniware_inventory_select on public.sop_uniware_inventory
  for select
  using (public.is_internal_staff());

-- ---------------------------------------------------------------------
-- sop_dark_store_inventory — new "UC App + PLS" tab's "On hand Inventory"
-- view, individual dark-store rows shown below the 5 warehouses (city
-- grouping: DTDC Bangalore/Gurgaon/Kolkata, SFX Mumbai/Hyderabad). Each
-- DTDC/SFX bucket in "Current Inventory" is actually an aggregate label
-- over multiple individual dark stores (27 as of 2026-09-22, confirmed
-- live -- corrects an earlier wrong assumption that only city-aggregated
-- totals existed). Rolled up from sop_uniware_inventory by
-- build_uniware_on_hand() in sync_sop_inventory.py; DARK_STORE_FACILITIES in
-- sop_common.py is the store -> city bucket mapping.
-- ---------------------------------------------------------------------
create table if not exists public.sop_dark_store_inventory (
  id bigserial primary key,
  city text not null,           -- the DTDC/SFX bucket this store belongs to
  store text not null,          -- individual facility code, e.g. 'PB-UC-BLR-NERALURU'
  sku text not null,
  on_hand numeric not null default 0,
  synced_at timestamptz not null default now(),
  unique (store, sku)
);

alter table public.sop_dark_store_inventory enable row level security;

drop policy if exists sop_dark_store_inventory_select on public.sop_dark_store_inventory;
create policy sop_dark_store_inventory_select on public.sop_dark_store_inventory
  for select
  using (public.is_internal_staff());

-- ---------------------------------------------------------------------
-- sop_facility_drr_doi — "UC App + PLS" tab's warehouse AND dark-store
-- DRR/DOI health view. facility_type 'WAREHOUSE' rows use a 10-day DRR
-- lookback; 'DARK_STORE' rows use 15 days (per Anish) and only exist for
-- those dark stores that have their own "UC sales trackr" block (a store
-- without one gets on-hand but no DRR/DOI; the blocks are discovered from
-- the sheet's own header row by find_trackr_title_cols in sop_common.py,
-- not from a hardcoded column table). DRR =
-- trailing N-day average from "UC sales trackr"'s per-facility Actual
-- Sales blocks (parse_uc_sales_trackr_facility_block in sop_common.py);
-- DOI = simple on_hand/DRR ratio (not a forward-series walk, unlike
-- sop_channel_drr_doi above).
-- ---------------------------------------------------------------------
create table if not exists public.sop_facility_drr_doi (
  id bigserial primary key,
  facility text not null,
  facility_type text not null,  -- 'WAREHOUSE' | 'DARK_STORE'
  sku text not null,
  drr numeric not null default 0,
  doi numeric,
  on_hand numeric not null default 0,
  synced_at timestamptz not null default now(),
  unique (facility, sku)
);

alter table public.sop_facility_drr_doi enable row level security;

drop policy if exists sop_facility_drr_doi_select on public.sop_facility_drr_doi;
create policy sop_facility_drr_doi_select on public.sop_facility_drr_doi
  for select
  using (public.is_internal_staff());

-- ---------------------------------------------------------------------
-- sop_sales_plan_actual — Sales: Plan vs Actual tab, current month,
-- channel x SKU. Synced from WH-Channel-SKU's "Dashboard" tab (projection,
-- derived from Sale plan x Channel Split) and "actual sales" tab's Q:S
-- block (actuals) by scripts/sync_sop_sales.py.
--
-- 'Others' channel rows always have projection = 0 (no Dashboard-tab
-- counterpart) -- the frontend renders this as a footnote, never silently
-- merges it into MT or drops it.
-- ---------------------------------------------------------------------
create table if not exists public.sop_sales_plan_actual (
  id bigserial primary key,
  month_start date not null,
  channel text not null,
  sku text not null,
  projection numeric not null default 0,
  actual numeric not null default 0,
  gap numeric generated always as (actual - projection) stored,
  synced_at timestamptz not null default now(),
  unique (month_start, channel, sku)
);

alter table public.sop_sales_plan_actual enable row level security;

drop policy if exists sop_sales_plan_actual_select on public.sop_sales_plan_actual;
create policy sop_sales_plan_actual_select on public.sop_sales_plan_actual
  for select
  using (public.is_internal_staff());

-- ---------------------------------------------------------------------
-- sop_daily_sales — Day-on-Day Sales tab. One row per (date, series, dim).
-- `series` selects which of the 6 daily blocks in the "actual sales" tab
-- the row came from; `dim` is a SKU code for every series except
-- 'by_channel', where it's a channel name.
-- ---------------------------------------------------------------------
create table if not exists public.sop_daily_sales (
  id bigserial primary key,
  sale_date date not null,
  series text not null,   -- 'by_sku' | 'by_channel' | 'by_sku_uc' | 'by_sku_amazon' |
                           -- 'by_sku_flipkart' | 'by_sku_mt'
  dim text not null,
  qty numeric not null default 0,
  synced_at timestamptz not null default now(),
  unique (sale_date, series, dim)
);

alter table public.sop_daily_sales enable row level security;

drop policy if exists sop_daily_sales_select on public.sop_daily_sales;
create policy sop_daily_sales_select on public.sop_daily_sales
  for select
  using (public.is_internal_staff());

-- ---------------------------------------------------------------------
-- sop_production_daily — Production Plan tab, live view. One row per
-- (date, sku, facility). Only 'COMBINED' ever has a non-null planned_qty
-- -- no per-facility split exists for PLANNED production in the source
-- sheet (a real limitation, not a bug -- see production_plan_snapshots
-- below for how the portal actually solves the "planned gets silently
-- overwritten by actual" problem instead of just reading this table's
-- live planned_qty for past dates).
-- ---------------------------------------------------------------------
create table if not exists public.sop_production_daily (
  id bigserial primary key,
  prod_date date not null,
  sku text not null,
  facility text not null,   -- 'COMBINED' | 'RONCH' | 'AMBER'
  planned_qty numeric,
  actual_qty numeric,
  synced_at timestamptz not null default now(),
  unique (prod_date, sku, facility)
);

alter table public.sop_production_daily enable row level security;

drop policy if exists sop_production_daily_select on public.sop_production_daily;
create policy sop_production_daily_select on public.sop_production_daily
  for select
  using (public.is_internal_staff());

-- ---------------------------------------------------------------------
-- production_plan_snapshots — frozen daily snapshot of planned production,
-- captured once a day (~09:55 AM IST, before that day's own Actual
-- Production cell can flip from a placeholder plan value to the true
-- actual -- a documented, real sheet behavior, not a bug we're working
-- around defensively for no reason) by
-- scripts/sync_sop_production_snapshot.py. Write-once: the sync script
-- always upserts with ON CONFLICT DO NOTHING, so a captured snapshot is
-- frozen forever even on an accidental re-run for the same date.
-- ---------------------------------------------------------------------
create table if not exists public.production_plan_snapshots (
  id bigserial primary key,
  snapshot_date date not null,
  sku text not null,
  facility text not null,   -- 'COMBINED' | 'RONCH' | 'AMBER'
  planned_qty numeric not null,
  captured_at timestamptz not null default now(),
  unique (snapshot_date, sku, facility)
);

alter table public.production_plan_snapshots enable row level security;

drop policy if exists production_plan_snapshots_select on public.production_plan_snapshots;
create policy production_plan_snapshots_select on public.production_plan_snapshots
  for select
  using (public.is_internal_staff());

-- ---------------------------------------------------------------------
-- PO Fulfillment + Channel Dispatch Plan tabs. Both are wholesale-
-- replaced per run_date by their sync scripts (delete then insert, not
-- upsert) -- unlike the fixed-shape tables above, these tables' row
-- COUNT varies run to run (PO volume, number of RESCHEDULE/PARTIAL
-- groups, etc.), so upsert's stable-key assumption doesn't hold.
-- ---------------------------------------------------------------------

-- sop_po_fulfillment_daily — date-wise PO fulfillment status, one row per
-- individual PO line per simulated day within the rolling 10-day window.
create table if not exists public.sop_po_fulfillment_daily (
  id bigserial primary key,
  run_date date not null,
  sim_date date not null,
  po_number text,
  warehouse text not null,
  channel text not null,       -- includes 'Amazon (Primarc)', kept distinct from 'Amazon'
  sku text not null,
  po_qty numeric not null,
  status text not null,        -- CONFIRMED | FULFILL | TRANSIT-FULFILL | PARTIAL/NEEDS IN-TRANSIT | RESCHEDULE
  detail text,
  synced_at timestamptz not null default now()
);
create index if not exists idx_sop_po_fulfillment_run on public.sop_po_fulfillment_daily(run_date);

alter table public.sop_po_fulfillment_daily enable row level security;
drop policy if exists sop_po_fulfillment_daily_select on public.sop_po_fulfillment_daily;
create policy sop_po_fulfillment_daily_select on public.sop_po_fulfillment_daily
  for select
  using (public.is_internal_staff());

-- sop_po_action_items — RESCHEDULE/PARTIAL rows grouped by SKU across the whole window.
create table if not exists public.sop_po_action_items (
  id bigserial primary key,
  run_date date not null,
  bucket text not null,        -- RESCHEDULE | PARTIAL
  sku text not null,
  total_qty numeric not null,
  note text,
  synced_at timestamptz not null default now()
);

alter table public.sop_po_action_items enable row level security;
drop policy if exists sop_po_action_items_select on public.sop_po_action_items;
create policy sop_po_action_items_select on public.sop_po_action_items
  for select
  using (public.is_internal_staff());

-- sop_po_shortfall_rca — production-shortfall RCA per SKU, trailing 14 days (today excluded),
-- against production_plan_snapshots. outcome stays 3-way distinguishable -- never collapse
-- NO_SHORTFALL_LIKELY_PO_VOLUME and UNAVAILABLE into one meaning.
create table if not exists public.sop_po_shortfall_rca (
  id bigserial primary key,
  run_date date not null,
  sku text not null,
  outcome text not null,       -- SHORTFALL_DATES_FOUND | NO_SHORTFALL_LIKELY_PO_VOLUME | UNAVAILABLE
  detail_dates jsonb,
  note text,
  synced_at timestamptz not null default now()
);

alter table public.sop_po_shortfall_rca enable row level security;
drop policy if exists sop_po_shortfall_rca_select on public.sop_po_shortfall_rca;
create policy sop_po_shortfall_rca_select on public.sop_po_shortfall_rca
  for select
  using (public.is_internal_staff());

-- sop_dispatch_plan — one row per (run_date, view_key, scope_type, scope, sku, doi_target).
-- scope_type='WAREHOUSE' rows are computed FIRST by the sync script and independently clamped;
-- scope_type='CHANNEL' scope='UC App + PLS' rows are the SUM of those 5 already-clamped warehouse
-- rows, never a separately-computed pooled figure -- see sync_sop_dispatch_plan.py's docstring.
create table if not exists public.sop_dispatch_plan (
  id bigserial primary key,
  run_date date not null,
  view_key text not null,           -- '+7' | '+15' | '+21' | '+30' | '+45' | '+60' | '+90' | 'PINNED'
  scope_type text not null,         -- CHANNEL | WAREHOUSE
  scope text not null,
  sku text not null,
  doi_target int not null,          -- 30 | 15 | 7 | 0
  on_hand numeric,
  po_out numeric,
  sales_expected numeric,
  projected_closing numeric,
  target_closing numeric,
  required_dispatch numeric,
  status text,
  projected_doi numeric,             -- null when projected_doi_flag is set
  projected_doi_flag text,           -- null | '>60' (walk didn't exhaust within 60 days) | 'insufficient data' (forecast ran out first)
  synced_at timestamptz not null default now()
);
create index if not exists idx_sop_dispatch_plan_run_view on public.sop_dispatch_plan(run_date, view_key);
-- Added 2026-09-23: which warehouse(s) drive a UC App + PLS channel row's non-ON-TRACK status
-- (comma-joined), since that status is the worst of the 5 warehouses, not the pooled closing.
alter table public.sop_dispatch_plan add column if not exists worst_warehouses text;

alter table public.sop_dispatch_plan enable row level security;
drop policy if exists sop_dispatch_plan_select on public.sop_dispatch_plan;
create policy sop_dispatch_plan_select on public.sop_dispatch_plan
  for select
  using (public.is_internal_staff());

-- sop_dispatch_production_check — one row per (run_date, view_key, sku): planned production vs
-- total required dispatch over the production lead-time window.
create table if not exists public.sop_dispatch_production_check (
  id bigserial primary key,
  run_date date not null,
  view_key text not null,
  doi_target int,                    -- 30 | 15 | 7 | 0 -- `required` is computed per DOI target
  sku text not null,
  production_planned numeric,
  required numeric,
  gap numeric,
  status text,                       -- SHORTFALL | ON TRACK | N/A
  synced_at timestamptz not null default now()
);
-- Added 2026-09-16: the sync always wrote one row per (view, DOI target, SKU) but had no column to
-- say WHICH target, so the portal couldn't filter and stacked all four sets into one table.
alter table public.sop_dispatch_production_check add column if not exists doi_target int;
-- Added 2026-09-23: available supply is now UC on-hand + in-transit + production planned, and
-- gap = total_available - required (was production_planned - required).
alter table public.sop_dispatch_production_check add column if not exists on_hand_in_transit numeric;
alter table public.sop_dispatch_production_check add column if not exists total_available numeric;

alter table public.sop_dispatch_production_check enable row level security;
drop policy if exists sop_dispatch_production_check_select on public.sop_dispatch_production_check;
create policy sop_dispatch_production_check_select on public.sop_dispatch_production_check
  for select
  using (public.is_internal_staff());

-- sop_dispatch_pinned_date — the Channel Dispatch Plan's pinned target date(s) (the business can
-- have more than one active at once -- e.g. 24-Sep-2026 and 30-Sep-2026 coexisted starting
-- 2026-09-15 -- so this is a normal multi-row table, not a singleton). Updated manually via SQL
-- when a date needs to move or a new one is added -- no write policy for authenticated/anon at
-- all, not even the usual service-role-only pattern's implicit "the sync script could write this
-- too": the sync script only ever READS it.
create table if not exists public.sop_dispatch_pinned_date (
  id bigserial primary key,
  pinned_date date not null,
  updated_at timestamptz not null default now()
);
-- Migrates a pre-existing singleton-era table (id bigserial primary key CHECK (id = 1)) to the
-- current multi-row shape -- safe/idempotent to re-run: a no-op once already migrated.
alter table public.sop_dispatch_pinned_date drop constraint if exists sop_dispatch_pinned_date_id_check;
create unique index if not exists sop_dispatch_pinned_date_pinned_date_idx on public.sop_dispatch_pinned_date(pinned_date);

alter table public.sop_dispatch_pinned_date enable row level security;
drop policy if exists sop_dispatch_pinned_date_select on public.sop_dispatch_pinned_date;
create policy sop_dispatch_pinned_date_select on public.sop_dispatch_pinned_date
  for select
  using (public.is_internal_staff());

-- ---------------------------------------------------------------------
-- Bootstrap/maintain the pinned dispatch dates (required once -- the sync script simply skips any
-- pinned date not present here). Add a new date, or re-run this whole block after the business
-- moves/adds one -- every statement is idempotent (on_conflict on the unique pinned_date index
-- above is a no-op for a date already present). To retire a pinned date once it's passed and no
-- longer needed, delete its row manually: delete from public.sop_dispatch_pinned_date where
-- pinned_date = '...';
insert into public.sop_dispatch_pinned_date (pinned_date) values ('2026-09-24')
  on conflict (pinned_date) do nothing;
insert into public.sop_dispatch_pinned_date (pinned_date) values ('2026-09-30')
  on conflict (pinned_date) do nothing;
-- ---------------------------------------------------------------------

-- ---------------------------------------------------------------------
-- Daily Dispatch Planner (S&OP tab 8) — output of the first-mile dispatch
-- engine, scripts/vendor/first_mile_dispatch.js, which is the SAME engine
-- the /first-mile-dispatch-decision skill runs. Verified 2026-09-17 to
-- produce byte-identical dispatch plans to the skill on identical input;
-- that parity is the whole point of vendoring rather than re-implementing.
--
-- Every table here is keyed (run_date, scenario) and wholesale-replaced per
-- run_date. `scenario` is the toggle the tab exposes:
--   'EXCLUDE_TODAY' — plan from finished goods on the floor right now
--   'INCLUDE_TODAY' — plan assuming today's production run also lands
-- The skill asks this as a question on every run (the FG snapshot carries no
-- timestamp, so it can't be inferred). The portal can't ask, so it computes
-- both and lets you flip between them.
-- ---------------------------------------------------------------------
create table if not exists public.sop_first_mile_plan (
  id bigserial primary key,
  run_date date not null,
  scenario text not null,          -- EXCLUDE_TODAY | INCLUDE_TODAY
  dispatch_date date not null,
  facility text not null,          -- RONCH | AMBER
  warehouse text not null,
  sku text not null,
  qty numeric not null,
  truck_total numeric not null,    -- whole-truck total, repeated on each SKU line of that truck
  eta date not null,
  reason text not null,            -- EMERGENCY | PILE-UP
  tier int,                        -- 0 = a committed PO goes unserved, 1-4 = DOI rungs 7/15/30/45,
                                    -- 5 = pile-gap toward the target split, 6 = nothing needed.
                                    -- Kept because reason flattens all seven into two words.
  synced_at timestamptz not null default now()
);
create index if not exists idx_sop_first_mile_plan_run
  on public.sop_first_mile_plan (run_date, scenario);

-- Plant-side picture: what's on the floor at each plant and what was made today.
-- fg_qty is dispatchable; hold_qty is real stock that is deliberately NOT dispatchable (QC /
-- quarantine / allocation) and is shown separately so it can't be mistaken for available supply.
-- production_raw is the sheet figure; production_yielded applies the engine's 0.9 factor.
create table if not exists public.sop_first_mile_plant (
  id bigserial primary key,
  run_date date not null,
  scenario text not null,
  facility text not null,
  sku text not null,
  fg_qty numeric not null default 0,
  hold_qty numeric not null default 0,
  production_raw numeric not null default 0,
  production_yielded numeric not null default 0,
  synced_at timestamptz not null default now(),
  unique (run_date, scenario, facility, sku)
);

create table if not exists public.sop_first_mile_fill_rate (
  id bigserial primary key,
  run_date date not null,
  scenario text not null,
  sku text not null,
  ordered numeric not null default 0,
  served numeric not null default 0,
  short numeric not null default 0,
  fill_pct numeric,
  hard_deficit numeric not null default 0,      -- short because supply never existed
  dispatch_fixable numeric not null default 0,  -- short that better routing could still recover
  synced_at timestamptz not null default now(),
  unique (run_date, scenario, sku)
);

create table if not exists public.sop_first_mile_facility_util (
  id bigserial primary key,
  run_date date not null,
  scenario text not null,
  facility text not null,
  opening_fg numeric not null default 0,
  production numeric not null default 0,
  dispatched numeric not null default 0,
  trucks int not null default 0,
  residual numeric not null default 0,
  synced_at timestamptz not null default now(),
  unique (run_date, scenario, facility)
);

alter table public.sop_first_mile_plan enable row level security;
alter table public.sop_first_mile_plant enable row level security;
alter table public.sop_first_mile_fill_rate enable row level security;
alter table public.sop_first_mile_facility_util enable row level security;

drop policy if exists sop_first_mile_plan_select on public.sop_first_mile_plan;
create policy sop_first_mile_plan_select on public.sop_first_mile_plan
  for select using (public.is_internal_staff());
drop policy if exists sop_first_mile_plant_select on public.sop_first_mile_plant;
create policy sop_first_mile_plant_select on public.sop_first_mile_plant
  for select using (public.is_internal_staff());
drop policy if exists sop_first_mile_fill_rate_select on public.sop_first_mile_fill_rate;
create policy sop_first_mile_fill_rate_select on public.sop_first_mile_fill_rate
  for select using (public.is_internal_staff());
drop policy if exists sop_first_mile_facility_util_select on public.sop_first_mile_facility_util;
create policy sop_first_mile_facility_util_select on public.sop_first_mile_facility_util
  for select using (public.is_internal_staff());
-- ---------------------------------------------------------------------

-- ---------------------------------------------------------------------
-- sop_first_mile_missed_po — the individual channel POs the dispatch plan
-- leaves short, replacing the per-SKU fill-rate table on the tab. An
-- aggregate tells you M3 Pro is 1,752 short; this tells you which order to
-- ring someone about.
--
-- status is derived from this plan's own simulation, NOT mirrored from
-- sop_po_fulfillment_daily: 'PARTIAL' when the trucks cover some of the
-- order, 'RESCHEDULE' when they cover none of it. The two tabs can disagree,
-- and that's correct -- PO Fulfillment simulates warehouse-side stock over a
-- 10-day window; this simulates plant->warehouse trucks over 15 days and
-- answers "given this plan, what still breaks".
--
-- ATTRIBUTION CAVEAT: the engine serves demand per (date, warehouse, SKU),
-- and several POs routinely share one bucket. Splitting a bucket shortfall
-- across them is an interpretation, done first-come-first-served in sheet
-- order -- the same order parse_po_fulfillment.js walks. The per-PO short
-- figures sum exactly to the headline short in sop_first_mile_fill_rate,
-- which is the invariant worth checking if this is ever changed.
--
-- po_number comes from Raw Data Sheet col 38 and so_number from col 37 --
-- note those columns' HEADERS are swapped relative to their data, so trust
-- the indices, not the labels.
-- ---------------------------------------------------------------------
create table if not exists public.sop_first_mile_missed_po (
  id bigserial primary key,
  run_date date not null,
  scenario text not null,          -- EXCLUDE_TODAY | INCLUDE_TODAY
  po_date date not null,
  po_number text,                  -- blank on ~19% of rows (no PO raised yet); renders as "–"
  so_number text,
  warehouse text not null,
  channel text not null,
  sku text not null,
  ordered numeric not null,
  served numeric not null,
  short numeric not null,
  status text not null,            -- PARTIAL | RESCHEDULE
  synced_at timestamptz not null default now()
);
create index if not exists idx_sop_first_mile_missed_po_run
  on public.sop_first_mile_missed_po (run_date, scenario);

alter table public.sop_first_mile_missed_po enable row level security;
drop policy if exists sop_first_mile_missed_po_select on public.sop_first_mile_missed_po;
create policy sop_first_mile_missed_po_select on public.sop_first_mile_missed_po
  for select using (public.is_internal_staff());
-- ---------------------------------------------------------------------

-- =======================================================================
-- Last Mile Tracking -- warehouse-to-customer delivery visibility, the
-- outbound counterpart to Dispatch Planning's inbound (vendor-to-UC)
-- shipment tracking. Modelled on a working operational report
-- ("Shipment Watch") that already covers 5 LSPs (Blue Dart, Delhivery,
-- DTDC, Holisol, Shadowfax) across Native's D2C/UC-App channels.
--
-- Written by two scripts (daily Uniware pull + hourly courier re-poll --
-- see each script for its own pipeline):
--   scripts/sync_last_mile_daily.py  -- pulls Sale Orders from Uniware,
--     collapses order-items to shipments, writes last_mile_watchlist
--   scripts/sync_last_mile_hourly.py -- re-polls each open shipment's
--     courier, updates last_mile_poll_state, computes the six rollup
--     tables below
--
-- The two tables immediately following (watchlist, poll_state) are
-- DURABLE STATE the pipeline reads AND writes across runs -- the daily
-- job populates watchlist, the hourly job updates poll_state on every
-- run, and both are read back on the next run. This is a deliberate
-- rebuild: a prior version of this pipeline (github.com's own Actions
-- environment has no persistent disk) kept this same state in Claude's
-- artifact database via a read-shard/run/write-shard dance purely
-- because it had nowhere else to put it. This portal already has
-- Postgres, so that whole workaround is gone -- these two tables ARE
-- the durable store now, exactly like every other stateful sync here
-- (see is_settled() in sync_to_supabase.py for the same pattern).
--
-- The six tables AFTER those two are one hourly run's rollup OUTPUT,
-- replaced/upserted wholesale each run -- there is no user-facing write
-- path on those, same discipline as every other sop_* table.
--
-- Internal-staff only (admin/management/operations, same gate as S&OP):
-- this is UC's own delivery operations data, not something a vendor
-- (who only supplies TO Uniware, not to the end customer) has any
-- reason to see.
-- =======================================================================

-- Watchlist: one row per SHIPMENT (an AWB), not per order-item -- a single
-- AWB carries several order items (measured 5.4x on real Native volume),
-- so tracking at item grain would multiply every courier call by five and
-- make "how many shipments are late" impossible to answer. Rebuilt whole
-- by sync_last_mile_daily.py's Sale Orders pull -- upserted on (awb), so
-- a shipment already on file keeps its poll_state history across rebuilds.
--
-- cohort is bookkeeping for the hourly job's own poll scheduling, not
-- shown directly in the UI: 'live' (dispatched recently, poll normally),
-- 'backlog' (dispatched a while ago, still open), 'no_dispatch_date'
-- (Uniware has no dispatch date yet), 'closed' (delivered/cancelled --
-- excluded from polling but kept on file for the run's coverage counts).
create table if not exists public.last_mile_watchlist (
  awb text primary key,
  courier_code text not null,
  adapter_id text not null,       -- bluedart | delhivery | dtdc | shadowfax | holisol | unmapped
  sale_order_codes text[] not null default '{}',
  sale_order_item_codes text[] not null default '{}',
  item_count int not null default 0,
  channel text,
  category text,                  -- RO | Locks | Spares | Refresh -- see scripts/last_mile_lib/product_category.py
  payment_type text,              -- COD | Prepaid | '' when the export predates the column
  facility_code text,
  city text,
  pincode text,
  shipping_provider text,
  created_at_uniware timestamptz,
  dispatch_date date,
  delivery_time timestamptz,
  item_status text,               -- Sale Order Item Status, e.g. DISPATCHED | DELIVERED | CANCELLED
  uniware_tracking_status text,   -- Uniware's own 89-value LSP-state enum
  uniware_courier_status text,    -- the raw per-carrier string behind it
  package_status_code text,
  promised_date date,
  promise_days int,
  promise_source text,            -- RULES | ASSUMED -- see awb_tracker/watchlist.py's SLA lookup
  promise_slacode text,
  days_since_dispatch numeric,    -- calendar days since dispatch_date, as of the daily pull
  cohort text,                    -- live | backlog | no_dispatch_date | closed
  needs_lsp_poll boolean not null default true,
  awb_pattern_ok boolean,
  last_pulled_at timestamptz not null default now()
);
-- last_mile_watchlist already existed before days_since_dispatch was added
-- (found missing 2026-09-18 when the hourly job read every shipment back
-- with this field silently None, since Shipment.days_since_dispatch had no
-- matching column) -- "create table if not exists" above won't
-- retroactively add it on an already-deployed database; this does, and is
-- a no-op if already there.
alter table public.last_mile_watchlist add column if not exists days_since_dispatch numeric;
-- Same reason, category added 2026-09-29 for the Alerts tab's Category column.
alter table public.last_mile_watchlist add column if not exists category text;

create index if not exists idx_last_mile_watchlist_cohort on public.last_mile_watchlist (cohort);
create index if not exists idx_last_mile_watchlist_needs_poll on public.last_mile_watchlist (needs_lsp_poll) where needs_lsp_poll;

alter table public.last_mile_watchlist enable row level security;
drop policy if exists last_mile_watchlist_select on public.last_mile_watchlist;
create policy last_mile_watchlist_select on public.last_mile_watchlist
  for select using (public.is_internal_staff());

-- Poll state: next_poll_at / terminal / confirmed per AWB -- the tiering
-- memory that makes the hourly job cheap. Lose this and every AWB gets
-- polled every hour forever; keep it and a shipment already confirmed
-- delivered, or not yet due for its next check, is skipped outright.
-- Written only by sync_last_mile_hourly.py.
-- next_poll_at is NULLABLE ON PURPOSE: PollState.record() (tiering.py) sets
-- it to None -- not a placeholder time -- for a return "settled on sight"
-- or a delivery that has just received its confirmation re-poll, meaning
-- "never poll this again," not "poll again now." A not-null default of
-- now() would be actively wrong here: it would schedule an immediate
-- re-poll for exactly the shipments the tiering logic just decided are
-- done. Found live 2026-09-18: the first real hourly run failed this
-- constraint on its very last write, after every rollup table (run,
-- coverage, dq_summary, lsp_perf, worst_lanes, alerts) had already
-- written successfully.
create table if not exists public.last_mile_poll_state (
  awb text primary key references public.last_mile_watchlist(awb) on delete cascade,
  next_poll_at timestamptz,
  terminal boolean not null default false,     -- delivered/RTO/lost -- never re-poll
  confirmed boolean not null default false,    -- an LSP call actually returned a result
  last_status text,
  last_polled_at timestamptz,
  poll_count int not null default 0,
  consecutive_failures int not null default 0,
  updated_at timestamptz not null default now()
);
-- last_mile_poll_state already existed with next_poll_at declared NOT NULL
-- -- "create table if not exists" above won't retroactively relax that on
-- an already-deployed database; this does, and is a no-op if already
-- relaxed.
alter table public.last_mile_poll_state alter column next_poll_at drop not null;
alter table public.last_mile_poll_state alter column next_poll_at drop default;

create index if not exists idx_last_mile_poll_state_due
  on public.last_mile_poll_state (next_poll_at) where not terminal;

alter table public.last_mile_poll_state enable row level security;
drop policy if exists last_mile_poll_state_select on public.last_mile_poll_state;
create policy last_mile_poll_state_select on public.last_mile_poll_state
  for select using (public.is_internal_staff());

-- One row per sync run -- run metadata, scope, and the headline counts
-- the page's KPI tiles read. The frontend always wants the latest, so it
-- queries "order by generated_at desc limit 1" rather than this table
-- needing a separate "is this the current run" flag.
create table if not exists public.last_mile_run (
  run_id text primary key,
  generated_at timestamptz not null,
  window_days int not null,
  health text not null,             -- ok | degraded | error -- see sync_last_mile.py
  last_daily_run_at timestamptz,
  last_hourly_run_at timestamptz,
  alerts_total int not null default 0,
  queue_rescue int not null default 0,
  queue_closed_failure int not null default 0,
  queue_data_quality int not null default 0,
  open_shipments int not null default 0,
  live_tracked int not null default 0,
  scope_channels text[],
  scope_note text,
  synced_at timestamptz not null default now()
);
create index if not exists idx_last_mile_run_generated_at on public.last_mile_run (generated_at desc);
-- total_lanes_active added 2026-09-29 for the Worst Lanes tab's Total lanes
-- KPI -- worst_lanes() only ever returns its curated top-25-worst subset,
-- so that count is not "how many lanes exist", only "how many made the
-- list". "create table if not exists" won't retroactively add this on an
-- already-deployed database; this does, and is a no-op if already there.
alter table public.last_mile_run add column if not exists total_lanes_active int;

alter table public.last_mile_run enable row level security;
drop policy if exists last_mile_run_select on public.last_mile_run;
create policy last_mile_run_select on public.last_mile_run
  for select using (public.is_internal_staff());

-- Coverage: how many shipments are actually being tracked vs excluded,
-- and why. Answers "is this dashboard seeing everything it should"
-- before anyone trusts the alerts below it.
create table if not exists public.last_mile_coverage (
  run_id text primary key references public.last_mile_run(run_id) on delete cascade,
  shipments_total int not null default 0,
  open_total int not null default 0,
  carrier_assigned int not null default 0,
  excluded_by_scope int not null default 0,
  excluded_by_adapter jsonb,        -- {adapter: count}
  excluded_reasons jsonb,           -- {reason: count}
  not_trackable_by_design int not null default 0,
  no_adapter_rule int not null default 0,
  synced_at timestamptz not null default now()
);

alter table public.last_mile_coverage enable row level security;
drop policy if exists last_mile_coverage_select on public.last_mile_coverage;
create policy last_mile_coverage_select on public.last_mile_coverage
  for select using (public.is_internal_staff());

-- Data quality: upstream problems in the SOURCE data (unmapped statuses,
-- unrecognised couriers, malformed or missing AWBs) -- distinct from
-- delivery performance. A high number here means the numbers below it
-- are not yet trustworthy, not that the couriers are doing badly.
create table if not exists public.last_mile_dq_summary (
  run_id text primary key references public.last_mile_run(run_id) on delete cascade,
  unmapped_status_distinct int not null default 0,
  unmapped_status_occurrences int not null default 0,
  unmapped_status_top jsonb,        -- [{value, count}, ...]
  unmapped_courier_distinct int not null default 0,
  unmapped_courier_occurrences int not null default 0,
  unmapped_courier_top jsonb,
  awb_pattern_distinct int not null default 0,
  awb_pattern_occurrences int not null default 0,
  awb_pattern_top jsonb,
  missing_awb_distinct int not null default 0,
  missing_awb_occurrences int not null default 0,
  missing_awb_top jsonb,
  synced_at timestamptz not null default now()
);

alter table public.last_mile_dq_summary enable row level security;
drop policy if exists last_mile_dq_summary_select on public.last_mile_dq_summary;
create policy last_mile_dq_summary_select on public.last_mile_dq_summary
  for select using (public.is_internal_staff());

-- Carrier performance: one row per LSP per run, over the trailing
-- window_days. courier_codes is the (sometimes many) Uniware courier
-- codes that roll up into this one LSP -- kept for drill-down, not
-- shown as a headline number.
create table if not exists public.last_mile_lsp_perf (
  id bigserial primary key,
  run_id text not null references public.last_mile_run(run_id) on delete cascade,
  lsp text not null,
  courier_codes text[],
  delivered int not null default 0,
  on_time int not null default 0,
  late int not null default 0,
  on_time_pct numeric,
  excluded int not null default 0,
  synced_at timestamptz not null default now(),
  unique (run_id, lsp)
);
create index if not exists idx_last_mile_lsp_perf_run on public.last_mile_lsp_perf (run_id);

alter table public.last_mile_lsp_perf enable row level security;
drop policy if exists last_mile_lsp_perf_select on public.last_mile_lsp_perf;
create policy last_mile_lsp_perf_select on public.last_mile_lsp_perf
  for select using (public.is_internal_staff());

-- Worst lanes: one row per (LSP x city) lane whose GRADED volume clears
-- the sync's minimum, worst on-time% first -- where Operations should
-- look first, not every lane in the network.
--
-- Grain is LSP x CITY, not pincode: performance.worst_lanes() aggregates
-- at 'lsp_city' because a single pincode rarely carries enough graded
-- volume to say anything defensible about a carrier. There is deliberately
-- no pincode or facility column here -- they do not exist at this grain,
-- and columns that are always null invite false confidence.
--
-- "graded" is the denominator that matters: shipments with a real promise
-- date that have actually resolved on-time or late. It is NOT the raw
-- shipment count -- anything still in flight, or carrying only an ASSUMED
-- promise, cannot be graded and is excluded (see excluded_assumed_promise).
--
-- ONE-TIME MIGRATION, conditional, not a plain drop: an earlier version of
-- this table shipped with a pincode/facility_code/volume/delivered/
-- avg_days_late shape that turned out not to match what
-- performance.worst_lanes() actually returns (see sync_last_mile_hourly.py's
-- fix, 2026-09-18). "create table if not exists" is a no-op against an
-- already-deployed table, so changing the column list below would silently
-- never apply to a live database without this.
--
-- The drop only fires if the OLD `pincode` column is still present, which
-- was true only while this table had zero rows on file (no hourly sync had
-- run yet). Once migrated, `pincode` is gone, this check is false forever
-- after, and re-running schema.sql stays a safe no-op for this table --
-- same "safe to re-run anytime" contract as the rest of this file. Do NOT
-- widen this to an unconditional drop; a future re-apply must never wipe
-- real alert/lane data.
do $$
begin
  if exists (
    select 1 from information_schema.columns
    where table_schema = 'public' and table_name = 'last_mile_worst_lanes' and column_name = 'pincode'
  ) then
    drop table public.last_mile_worst_lanes;
  end if;
end $$;

create table if not exists public.last_mile_worst_lanes (
  id bigserial primary key,
  run_id text not null references public.last_mile_run(run_id) on delete cascade,
  lsp text not null,
  city text,
  graded int not null default 0,        -- on_time + late, the gradeable population
  late int not null default 0,
  on_time_pct numeric,
  avg_transit_days numeric,
  p85_transit_days numeric,             -- the tail, which an average hides
  promised_tat_days int,                -- SERVICEABILITYRULES_DP's promise for this
                                         -- lane -- mode of promise_days among its
                                         -- non-ASSUMED graded deliveries, null if
                                         -- every delivery here was ASSUMED
  active int not null default 0,        -- still in flight on this lane
  breached int not null default 0,
  rto_in_flight int not null default 0,
  excluded_assumed_promise int not null default 0,
  synced_at timestamptz not null default now()
);
create index if not exists idx_last_mile_worst_lanes_run on public.last_mile_worst_lanes (run_id);
-- promised_tat_days added 2026-09-29 for the Worst Lanes tab's Promised TAT
-- column -- "create table if not exists" won't retroactively add it on an
-- already-deployed database; this does, and is a no-op if already there.
alter table public.last_mile_worst_lanes add column if not exists promised_tat_days int;

alter table public.last_mile_worst_lanes enable row level security;
drop policy if exists last_mile_worst_lanes_select on public.last_mile_worst_lanes;
create policy last_mile_worst_lanes_select on public.last_mile_worst_lanes
  for select using (public.is_internal_staff());

-- Alerts: one row per shipment currently flagged. This is the
-- actionable queue -- everything else on the page is context for this
-- table. bucket groups flags by what kind of action is needed:
--   rescue         -- still fixable (stuck, no pickup, breached SLA,
--                     failed delivery attempt) -- Operations should chase
--   closed_failure -- resolved but badly (lost, RTO) -- for reporting,
--                     not action
--   data_quality   -- cannot be judged (AWB not found, no adapter rule)
--                     -- a pipeline gap, not a delivery failure
-- primary_flag is the single most-actionable flag when a shipment trips
-- several (severity order lives in sync_last_mile.py); flags carries the
-- full set for anyone who wants it.
create table if not exists public.last_mile_alerts (
  id bigserial primary key,
  run_id text not null references public.last_mile_run(run_id) on delete cascade,
  awb text not null,
  flags text[] not null default '{}',
  primary_flag text not null,
  bucket text not null check (bucket in ('rescue', 'closed_failure', 'data_quality')),
  severity int,
  lsp text,
  courier_code text,
  facility_code text,
  city text,
  pincode text,
  channel text,
  category text,                  -- RO | Locks | Spares | Refresh -- see scripts/last_mile_lib/product_category.py
  payment_type text,
  sale_order_codes text[],
  item_count int,
  status text,
  raw_status text,
  status_source text,
  status_at timestamptz,
  last_scan_location text,
  promised_date date,
  promise_source text,
  days_overdue numeric,
  days_since_dispatch numeric,
  hours_since_scan numeric,
  attempts int,
  ndr_reason text,
  notes text,
  synced_at timestamptz not null default now(),
  unique (run_id, awb)
);
create index if not exists idx_last_mile_alerts_run on public.last_mile_alerts (run_id);
create index if not exists idx_last_mile_alerts_bucket on public.last_mile_alerts (run_id, bucket);

-- severity was originally `text`; alerts.Alert.severity is an int (e.g. 80),
-- so a live database created before this line existed still has the wrong
-- type -- same "create table if not exists is a no-op on an existing table"
-- trap as last_mile_worst_lanes above. Unlike that table, this is a single
-- column, so a direct alter is enough rather than a conditional drop -- and
-- it is safe to run unconditionally on every re-apply: converting an
-- already-int column to int via `using severity::int` is a harmless no-op,
-- so this line never needs to be removed once it has taken effect.
alter table public.last_mile_alerts alter column severity type int using severity::int;

-- Parity with shipment_tracking (the AWB tracker's inbound, vendor-to-UC
-- counterpart -- see that table's comment above): destination,
-- expected_delivery_date and last_scan_text are the carrier's OWN claims off
-- the same LSP poll that already fills last_scan_location, and raw is the
-- full parsed response, same "for fields not modeled above" purpose as
-- shipment_tracking.raw. expected_delivery_date is the carrier's promise,
-- distinct from promised_date (our own SLA-rule-derived promise) -- both are
-- kept since they can disagree. last_mile_alerts already existed before
-- these were added -- "create table if not exists" above won't retroactively
-- add them on an already-deployed database; this does, and is a no-op if
-- already there.
alter table public.last_mile_alerts add column if not exists destination text;
alter table public.last_mile_alerts add column if not exists expected_delivery_date date;
alter table public.last_mile_alerts add column if not exists last_scan_text text;
alter table public.last_mile_alerts add column if not exists raw jsonb;
-- category added 2026-09-29 for the Alerts tab's Category column, same
-- "create table if not exists is a no-op on an existing table" reason.
alter table public.last_mile_alerts add column if not exists category text;

alter table public.last_mile_alerts enable row level security;
drop policy if exists last_mile_alerts_select on public.last_mile_alerts;
create policy last_mile_alerts_select on public.last_mile_alerts
  for select using (public.is_internal_staff());
-- ---------------------------------------------------------------------

-- Ops' own hand-entered status on an alerted AWB (Alerts tab's Flag column
-- dropdown) -- deliberately a SEPARATE table, keyed on awb alone, not a
-- column on last_mile_alerts. Every hourly sync writes a brand-new run_id
-- and upserts on (run_id, awb) (see sync_last_mile_hourly.py), so even the
-- same AWB gets an entirely new row next run -- anything written onto
-- last_mile_alerts itself would vanish the moment the next sync's run
-- becomes "latest". This table is never touched by the sync script, so a
-- note survives across runs until the team changes or clears it.
create table if not exists public.last_mile_alert_status (
  awb text primary key,
  status text,
  updated_at timestamptz not null default now(),
  updated_by uuid references auth.users(id) on delete set null,
  updated_by_name text
);

-- closed added after the table's first release: "Close alert" lets ops
-- suppress an AWB from the Alerts tab outright, independent of (and
-- survives alongside) whatever status text is set -- see useLastMileData.js'
-- closeAlert(). status was originally `not null`; closing an AWB that never
-- had a status set needs to insert a row without one, so that constraint is
-- dropped here (safe to re-run: a no-op once already dropped).
alter table public.last_mile_alert_status alter column status drop not null;
alter table public.last_mile_alert_status add column if not exists closed boolean not null default false;

alter table public.last_mile_alert_status enable row level security;

drop policy if exists last_mile_alert_status_select on public.last_mile_alert_status;
create policy last_mile_alert_status_select on public.last_mile_alert_status
  for select using (public.is_internal_staff());

-- Same three roles that can see the Last Mile section at all (admin,
-- management, operations -- see AdminApp.vue's canSeeLastMile) can write
-- here; is_internal_staff() doesn't currently distinguish them (same
-- known gap as every other internal table in this schema).
drop policy if exists last_mile_alert_status_upsert on public.last_mile_alert_status;
create policy last_mile_alert_status_upsert on public.last_mile_alert_status
  for insert with check (public.is_internal_staff());

drop policy if exists last_mile_alert_status_update on public.last_mile_alert_status;
create policy last_mile_alert_status_update on public.last_mile_alert_status
  for update using (public.is_internal_staff()) with check (public.is_internal_staff());
-- ---------------------------------------------------------------------

-- Open shipments: the FULL "not complete, not RTO" population -- every AWB
-- in cohort (live, backlog, no_dispatch_date), whether or not it currently
-- trips an alert. last_mile_alerts is a deliberately CURATED subset (only
-- shipments evaluate() actually flags); this table is the superset it's
-- drawn from, which is the real entry point into "what does this pipeline
-- still need to track to completion" -- a shipment moving fine, not yet
-- overdue, belongs here even though it never becomes an alert.
--
-- cohort in (closed, excluded) is the EXIT: those rows simply stop
-- appearing here on the next run, same as they already stop appearing in
-- alerts and in coverage_funnel()'s open_ships. That's the whole entry/exit
-- contract this table makes visible as actual rows instead of only an
-- aggregate count (performance.coverage_funnel()'s open_total).
create table if not exists public.last_mile_open_shipments (
  id bigserial primary key,
  run_id text not null references public.last_mile_run(run_id) on delete cascade,
  awb text not null,
  cohort text not null,           -- live | backlog | no_dispatch_date
  lsp text,
  courier_code text,
  facility_code text,
  city text,
  pincode text,
  channel text,
  payment_type text,
  sale_order_codes text[],
  item_count int,
  -- Same fused (carrier-poll-aware) status alerts.fuse() computes -- not
  -- just Uniware's own value -- so a healthy shipment shows the same
  -- quality of status an alerted one does, not a downgraded view.
  status text,
  raw_status text,
  status_source text,             -- lsp | uniware | none
  status_at timestamptz,
  promised_date date,
  promise_source text,
  days_overdue numeric,
  days_since_dispatch numeric,
  -- Whether THIS shipment also appears in last_mile_alerts this run, and
  -- with what -- so the UI can highlight the alerted rows inline instead
  -- of needing a second table join to know which ones already have eyes on them.
  has_alert boolean not null default false,
  primary_flag text,
  bucket text,
  synced_at timestamptz not null default now(),
  unique (run_id, awb)
);
create index if not exists idx_last_mile_open_shipments_run on public.last_mile_open_shipments (run_id);
create index if not exists idx_last_mile_open_shipments_cohort on public.last_mile_open_shipments (run_id, cohort);
create index if not exists idx_last_mile_open_shipments_alert on public.last_mile_open_shipments (run_id, has_alert);

-- Same shipment_tracking parity as last_mile_alerts above, extended here too
-- so a shipment that hasn't (yet) tripped an alert gets the same quality of
-- carrier detail as one that has -- this table's whole point is not being a
-- downgraded view of the curated alerts subset. last_scan_location wasn't on
-- this table at all before (only on last_mile_alerts); the other three are
-- the same AWB-tracker-parity fields. No-op if already applied.
alter table public.last_mile_open_shipments add column if not exists last_scan_location text;
alter table public.last_mile_open_shipments add column if not exists destination text;
alter table public.last_mile_open_shipments add column if not exists expected_delivery_date date;
alter table public.last_mile_open_shipments add column if not exists last_scan_text text;
alter table public.last_mile_open_shipments add column if not exists raw jsonb;

alter table public.last_mile_open_shipments enable row level security;
drop policy if exists last_mile_open_shipments_select on public.last_mile_open_shipments;
create policy last_mile_open_shipments_select on public.last_mile_open_shipments
  for select using (public.is_internal_staff());
-- ---------------------------------------------------------------------

-- Real SERVICEABILITYRULES_DP rows, synced from Jarvis query 562880 by
-- scripts/sync_last_mile_sla_rules.py -- run MANUALLY, by hand, on a
-- VPN-connected laptop, roughly weekly (rules change rarely, so no
-- scheduled runner is worth the infrastructure for this one piece).
-- Jarvis is IP-gated at Cloudflare's edge (confirmed 2026-09-18 -- a
-- GitHub-hosted runner got Cloudflare's own "Attention Required" block
-- page, not an auth error), so this table can only ever be refreshed
-- from VPN-reachable compute; nothing about that changes by running it
-- by hand instead of on a schedule.
--
-- Wholesale replaced each run (delete-then-insert), same convention as
-- mm_rate_card. Read back by sync_last_mile_daily.py (GitHub-hosted, no
-- VPN needed for THIS read -- it is a plain Supabase query, not a Jarvis
-- call) to materialise the local CSV
-- scripts/last_mile_lib/reference/serviceability_rules_active.csv,
-- which scripts/last_mile_lib/sla.py's SlaRules() already reads. Until
-- this table has real rows, that CSV stays header-only and every promise
-- falls through to ASSUMED -- exactly today's behaviour, unchanged.
create table if not exists public.last_mile_sla_rules (
  id bigserial primary key,
  pincode text,
  city text,
  warehouse text,
  lsp_partner text,
  slacode text,
  is_active boolean not null default true,
  synced_at timestamptz not null default now()
);
create index if not exists idx_last_mile_sla_rules_pincode on public.last_mile_sla_rules (pincode);
create index if not exists idx_last_mile_sla_rules_city on public.last_mile_sla_rules (city);

alter table public.last_mile_sla_rules enable row level security;
drop policy if exists last_mile_sla_rules_select on public.last_mile_sla_rules;
create policy last_mile_sla_rules_select on public.last_mile_sla_rules
  for select using (public.is_internal_staff());
-- ---------------------------------------------------------------------

-- =====================================================================
-- SLA section (Trends + Week-N RCA) -- added 2026-09-24
-- =====================================================================
-- Source is Jarvis (Snowflake via Redash), which is IP-gated at
-- Cloudflare to UC's VPN -- so, like last_mile_sla_rules above, these
-- tables are written ONLY from a VPN-connected machine: Anish's Mac runs
-- ~/.claude/scripts/sla_portal/sync_sla_portal.js on a launchd schedule
-- (com.anish.sla-portal-sync) with the service-role key. No GitHub
-- Actions workflow writes here.

-- Trends tab: one row per (promised-delivery week, city_key). city_key is
-- the raw Jarvis CITY slug for the 5 warehouse cities and the 9 MFC
-- cities, and the literal 'other' for every other city combined.
-- Only raw counts/sums are stored, never ratios, so the monthly view can
-- sum weeks and re-derive every ratio correctly on the client.
create table if not exists public.sla_trend_weekly (
  id bigserial primary key,
  week_start date not null,
  week_no int,
  city_key text not null,
  city_group text not null,            -- 'wh' | 'mfc' | 'other'
  orders int not null default 0,       -- delivered, net orders
  tat_sum numeric not null default 0,  -- sum(actual_tat days)
  tat_n int not null default 0,
  on_time int not null default 0,
  ds_facility_orders int not null default 0,  -- shipped from the city's own dark store (SDD demand)
  sdd_lsp_orders int not null default 0,      -- carried by the city's SDD LSP (Raftaar / SFX DS)
  sfx_mfc_orders int not null default 0,      -- shipped from a PB-UC-SFX-* MFC
  sfx_orders int not null default 0,          -- any Shadowfax DSP code
  synced_at timestamptz not null default now(),
  unique (week_start, city_key)
);
create index if not exists idx_sla_trend_weekly_week on public.sla_trend_weekly (week_start);

alter table public.sla_trend_weekly enable row level security;
drop policy if exists sla_trend_weekly_select on public.sla_trend_weekly;
create policy sla_trend_weekly_select on public.sla_trend_weekly
  for select using (public.is_internal_staff());

-- RCA tab: one row per sync run. payload is the full view model emitted
-- by parse_late_delivery_rca.js --portal-json (Overview, RCA Breakdown +
-- deep dive, SLA View's 7 cards, Open SLA Breaches) for the week chosen
-- by the display rule: Wed-Sun -> current week, Mon/Tue -> previous week
-- (the current week is too immature to analyse early in the week).
-- The frontend reads only the newest row; the sync keeps the last 8.
create table if not exists public.sla_rca_run (
  id bigserial primary key,
  generated_at timestamptz not null default now(),
  week_no int not null,
  week_start date not null,
  shadowfax_map_as_of timestamptz,  -- mtime of the reused Shadowfax classification map (null = none)
  payload jsonb not null,
  synced_at timestamptz not null default now()
);
create index if not exists idx_sla_rca_run_generated on public.sla_rca_run (generated_at desc);

alter table public.sla_rca_run enable row level security;
drop policy if exists sla_rca_run_select on public.sla_rca_run;
create policy sla_rca_run_select on public.sla_rca_run
  for select using (public.is_internal_staff());
-- ---------------------------------------------------------------------

-- SLA trends: product split (RO vs Locks) -- added 2026-09-25 for the
-- Logistics Health Card's "SLA & Demand Share" view. Existing rows are RO.
-- Locks = query 559060's filter (customer_category_key not ro_purchase,
-- order_type not D2C_RO). Safe to re-run.
alter table public.sla_trend_weekly add column if not exists product text not null default 'ro';
alter table public.sla_trend_weekly drop constraint if exists sla_trend_weekly_week_start_city_key_key;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'sla_trend_weekly_product_week_city_key') then
    alter table public.sla_trend_weekly
      add constraint sla_trend_weekly_product_week_city_key unique (product, week_start, city_key);
  end if;
end $$;

-- Logistics Health Card › SLA Adherence -- added 2026-09-28. Delivered orders
-- and on-time counts by carrying LSP (not city-gated): DTDC Raftaar
-- (dtdc_raftaar*) and SFX dark store (sfx* except sfx_ndd*). Other = orders /
-- on_time minus these two.
alter table public.sla_trend_weekly add column if not exists raftaar_orders int not null default 0;
alter table public.sla_trend_weekly add column if not exists raftaar_on_time int not null default 0;
alter table public.sla_trend_weekly add column if not exists sfx_ds_orders int not null default 0;
alter table public.sla_trend_weekly add column if not exists sfx_ds_on_time int not null default 0;
-- Days mode of the same view: ACTUAL_TAT sum/count per LSP (average SLA = sum / n).
alter table public.sla_trend_weekly add column if not exists raftaar_tat_sum numeric not null default 0;
alter table public.sla_trend_weekly add column if not exists raftaar_tat_n int not null default 0;
alter table public.sla_trend_weekly add column if not exists sfx_ds_tat_sum numeric not null default 0;
alter table public.sla_trend_weekly add column if not exists sfx_ds_tat_n int not null default 0;
-- ---------------------------------------------------------------------

-- Logistics Health Card › Delayed Orders -- added 2026-09-25.
-- One row per (product, order week). product: 'spares' (Jarvis 578703
-- modified_spares_v2) | 'refresh' (579905 Refresh Kit Delivery RCA). d3/d5/
-- d10/d15 are MUTUALLY EXCLUSIVE bands of days past promise (4-5, 6-10,
-- 11-15, 16+), counting distinct orders; open orders past promise count
-- (delay measured to today); cancelled/undelivered (RTO) orders excluded.
-- Written only from the VPN-side sync (~/.claude/scripts/sla_portal/).
create table if not exists public.health_delay_weekly (
  id bigserial primary key,
  product text not null,
  week_start date not null,
  week_no int,
  orders int not null default 0,
  d3 int not null default 0,
  d5 int not null default 0,
  d10 int not null default 0,
  d15 int not null default 0,
  synced_at timestamptz not null default now(),
  unique (product, week_start)
);
alter table public.health_delay_weekly enable row level security;
drop policy if exists health_delay_weekly_select on public.health_delay_weekly;
create policy health_delay_weekly_select on public.health_delay_weekly
  for select using (public.is_internal_staff());

-- The delayed orders behind health_delay_weekly's counts (4+ days past promise), one row per
-- (product, order), same order-week window -- added 2026-10-01 for the Health Card CSV.
-- The sync upserts each run, then deletes that product's rows it didn't touch.
create table if not exists public.health_delay_orders (
  id bigserial primary key,
  product text not null,
  order_code text not null,
  week_start date not null,
  week_no int,
  delay_days int not null,
  band text not null,
  order_date text,
  promised_date text,
  shipped_date text,
  delivered_date text,
  current_status text,
  shipment_status text,
  city text,
  wh text,
  partner text,
  dsp text,
  docket_no text,
  sku text,
  synced_at timestamptz not null default now(),
  unique (product, order_code)
);
alter table public.health_delay_orders enable row level security;
drop policy if exists health_delay_orders_select on public.health_delay_orders;
create policy health_delay_orders_select on public.health_delay_orders
  for select using (public.is_internal_staff());
-- ---------------------------------------------------------------------

-- SLA › Trends › On-Time Delivery for Spares / Refresh, by partner type -- added 2026-09-25.
-- One row per (product, order week, partner). product: 'spares' (Jarvis 578703) |
-- 'refresh' (579905). partner: 'uc' | 'sterling' | 'sterling_lite' (the queries'
-- "Supply::multi-filter"; "Partner not assigned" is left out). delivered = distinct
-- delivered orders; on_time = those delivered on/before the query's own promise.
-- Cancelled/RTO excluded. Written only from the VPN-side sync.
create table if not exists public.sla_partner_otd_weekly (
  id bigserial primary key,
  product text not null,
  week_start date not null,
  week_no int,
  partner text not null,
  delivered int not null default 0,
  on_time int not null default 0,
  synced_at timestamptz not null default now(),
  unique (product, week_start, partner)
);
alter table public.sla_partner_otd_weekly enable row level security;
drop policy if exists sla_partner_otd_weekly_select on public.sla_partner_otd_weekly;
create policy sla_partner_otd_weekly_select on public.sla_partner_otd_weekly
  for select using (public.is_internal_staff());
-- ---------------------------------------------------------------------

-- SLA › SLA change alerts (2026-09-29). Pincodes of the RCA week whose delivered RO orders
-- over the RCA week + 4 previous promised weeks number >= 5 and are < 88% on time. Written by
-- sync_sla_portal.js step 1c (upsert, then this week's stale pincodes deleted).
create table if not exists public.sla_pincode_alert (
  week_start date not null,
  pincode text not null,
  city text,
  orders int not null default 0,
  late int not null default 0,
  on_time_pct numeric,
  avg_promised_tat numeric,
  avg_actual_tat numeric,
  synced_at timestamptz not null default now(),
  primary key (week_start, pincode)
);
alter table public.sla_pincode_alert enable row level security;
drop policy if exists sla_pincode_alert_select on public.sla_pincode_alert;
create policy sla_pincode_alert_select on public.sla_pincode_alert
  for select using (public.is_internal_staff());

-- The "SLA revised" Yes/No toggle per pincode per RCA week (browser-written). Kept apart from
-- sla_pincode_alert so a sync run never resets it.
create table if not exists public.sla_pincode_revised (
  week_start date not null,
  pincode text not null,
  revised boolean not null default false,
  updated_by text,
  updated_at timestamptz not null default now(),
  primary key (week_start, pincode)
);
alter table public.sla_pincode_revised enable row level security;
drop policy if exists sla_pincode_revised_select on public.sla_pincode_revised;
create policy sla_pincode_revised_select on public.sla_pincode_revised
  for select using (public.is_internal_staff());
drop policy if exists sla_pincode_revised_insert on public.sla_pincode_revised;
create policy sla_pincode_revised_insert on public.sla_pincode_revised
  for insert with check (public.is_internal_staff());
drop policy if exists sla_pincode_revised_update on public.sla_pincode_revised;
create policy sla_pincode_revised_update on public.sla_pincode_revised
  for update using (public.is_internal_staff()) with check (public.is_internal_staff());
drop policy if exists sla_pincode_revised_delete on public.sla_pincode_revised;
create policy sla_pincode_revised_delete on public.sla_pincode_revised
  for delete using (public.is_internal_staff());
grant select, insert, update, delete on public.sla_pincode_revised to authenticated;
-- ---------------------------------------------------------------------

-- =======================================================================
-- Spares section -- added 2026-09-28. Four views (Summary, Spares Inventory,
-- Warehouse stock, Appendix) over the "Spare automations" sheet's
-- "SKU list and uni data" tab plus a live Uniware good/bad snapshot.
--
-- spares_sku_master / spares_wh_inventory are synced (service_role only,
-- scripts/sync_spares.py). spares_status_override / spares_vendor_override /
-- spares_category_override are the Appendix's manual edits and are the ONLY
-- tables in this block the browser writes. Effective status is resolved in the
-- frontend: override if present, else effective category (override, else sheet)
-- Discontinued -> Obsolete, else in sheet -> Ongoing, else NA.
-- So a row nobody has edited keeps following the sheet; an edit wins for good
-- (deleting the override = "reset to auto").
-- =======================================================================

-- One row per SKU in the sheet tab. Per-warehouse columns are the sheet's 5
-- blocks (GGN, BLR, BOM, KOL, HYD); the sheet's own GGN/KOL exclude Pataudi/Panchla,
-- which is why DOI is NOT stored here -- the frontend recomputes it on clubbed
-- Uniware stock. delivery_* is text: a date ("24-Sep") or "GRN Pending".
create table if not exists public.spares_sku_master (
  sku text primary key,
  category text,
  sheet_vendor text,
  total_drr numeric not null default 0,
  drr_ggn numeric not null default 0,
  drr_blr numeric not null default 0,
  drr_bom numeric not null default 0,
  drr_kol numeric not null default 0,
  drr_hyd numeric not null default 0,
  in_transit_ggn numeric not null default 0,
  in_transit_blr numeric not null default 0,
  in_transit_bom numeric not null default 0,
  in_transit_kol numeric not null default 0,
  in_transit_hyd numeric not null default 0,
  delivery_ggn text,
  delivery_blr text,
  delivery_bom text,
  delivery_kol text,
  delivery_hyd text,
  next_dispatch_date text,
  next_dispatch_qty numeric,
  sheet_order int,
  synced_at timestamptz not null default now()
);
alter table public.spares_sku_master enable row level security;
drop policy if exists spares_sku_master_select on public.spares_sku_master;
create policy spares_sku_master_select on public.spares_sku_master
  for select using (public.is_internal_staff());

-- Uniware good (inventory) + bad (badInventory) per facility x SKU, for EVERY
-- SKU stocked at the 7 warehouse facilities (Pataudi / Panchla kept separate --
-- clubbing is a view concern). Wholesale-replaced each run.
create table if not exists public.spares_wh_inventory (
  id bigserial primary key,
  facility text not null,
  sku text not null,
  good_qty numeric not null default 0,
  bad_qty numeric not null default 0,
  synced_at timestamptz not null default now(),
  unique (facility, sku)
);
alter table public.spares_wh_inventory enable row level security;
drop policy if exists spares_wh_inventory_select on public.spares_wh_inventory;
create policy spares_wh_inventory_select on public.spares_wh_inventory
  for select using (public.is_internal_staff());

-- Per-warehouse DRR from Jarvis 485614 (the query the sheet's 'DRR Raw' tab was a
-- paste of): max(L30/30, L15/15) per SKU x planning warehouse (GGN excludes Pataudi,
-- as in the sheet). Written by the local launchd sync_sla_portal.js (Jarvis is VPN-
-- gated, so GitHub Actions can't); upserted then stale pairs deleted each run.
-- Supersedes spares_sku_master.drr_* / total_drr, which are no longer synced.
create table if not exists public.spares_drr (
  sku text not null,
  wh text not null check (wh in ('ggn', 'blr', 'bom', 'kol', 'hyd')),
  drr numeric not null default 0,
  l30_sales numeric not null default 0,
  l15_sales numeric not null default 0,
  synced_at timestamptz not null default now(),
  primary key (sku, wh)
);
alter table public.spares_drr enable row level security;
drop policy if exists spares_drr_select on public.spares_drr;
create policy spares_drr_select on public.spares_drr
  for select using (public.is_internal_staff());

-- Appendix: manual status per SKU x facility (facility = Uniware code).
create table if not exists public.spares_status_override (
  sku text not null,
  facility text not null,
  status text not null check (status in ('Ongoing', 'Obsolete', 'NA')),
  updated_by text,
  updated_at timestamptz not null default now(),
  primary key (sku, facility)
);
alter table public.spares_status_override enable row level security;
drop policy if exists spares_status_override_select on public.spares_status_override;
create policy spares_status_override_select on public.spares_status_override
  for select using (public.is_internal_staff());
drop policy if exists spares_status_override_insert on public.spares_status_override;
create policy spares_status_override_insert on public.spares_status_override
  for insert with check (public.is_internal_staff());
drop policy if exists spares_status_override_update on public.spares_status_override;
create policy spares_status_override_update on public.spares_status_override
  for update using (public.is_internal_staff()) with check (public.is_internal_staff());
drop policy if exists spares_status_override_delete on public.spares_status_override;
create policy spares_status_override_delete on public.spares_status_override
  for delete using (public.is_internal_staff());
grant select, insert, update, delete on public.spares_status_override to authenticated;

-- Appendix: manual vendor, one per SKU (applies at every warehouse).
create table if not exists public.spares_vendor_override (
  sku text primary key,
  vendor text not null,
  updated_by text,
  updated_at timestamptz not null default now()
);
alter table public.spares_vendor_override enable row level security;
drop policy if exists spares_vendor_override_select on public.spares_vendor_override;
create policy spares_vendor_override_select on public.spares_vendor_override
  for select using (public.is_internal_staff());
drop policy if exists spares_vendor_override_insert on public.spares_vendor_override;
create policy spares_vendor_override_insert on public.spares_vendor_override
  for insert with check (public.is_internal_staff());
drop policy if exists spares_vendor_override_update on public.spares_vendor_override;
create policy spares_vendor_override_update on public.spares_vendor_override
  for update using (public.is_internal_staff()) with check (public.is_internal_staff());
drop policy if exists spares_vendor_override_delete on public.spares_vendor_override;
create policy spares_vendor_override_delete on public.spares_vendor_override
  for delete using (public.is_internal_staff());
grant select, insert, update, delete on public.spares_vendor_override to authenticated;

-- Appendix: manual category, one per SKU. Used everywhere the sheet category is
-- (Summary scope, Discontinued -> Obsolete auto-status).
create table if not exists public.spares_category_override (
  sku text primary key,
  category text not null,
  updated_by text,
  updated_at timestamptz not null default now()
);
alter table public.spares_category_override enable row level security;
drop policy if exists spares_category_override_select on public.spares_category_override;
create policy spares_category_override_select on public.spares_category_override
  for select using (public.is_internal_staff());
drop policy if exists spares_category_override_insert on public.spares_category_override;
create policy spares_category_override_insert on public.spares_category_override
  for insert with check (public.is_internal_staff());
drop policy if exists spares_category_override_update on public.spares_category_override;
create policy spares_category_override_update on public.spares_category_override
  for update using (public.is_internal_staff()) with check (public.is_internal_staff());
drop policy if exists spares_category_override_delete on public.spares_category_override;
create policy spares_category_override_delete on public.spares_category_override
  for delete using (public.is_internal_staff());
grant select, insert, update, delete on public.spares_category_override to authenticated;

-- Summary's "Stock out & 0-7 DOI spares" list: free-text remark, one per SKU.
create table if not exists public.spares_remark (
  sku text primary key,
  remark text not null,
  updated_by text,
  updated_at timestamptz not null default now()
);
alter table public.spares_remark enable row level security;
drop policy if exists spares_remark_select on public.spares_remark;
create policy spares_remark_select on public.spares_remark
  for select using (public.is_internal_staff());
drop policy if exists spares_remark_insert on public.spares_remark;
create policy spares_remark_insert on public.spares_remark
  for insert with check (public.is_internal_staff());
drop policy if exists spares_remark_update on public.spares_remark;
create policy spares_remark_update on public.spares_remark
  for update using (public.is_internal_staff()) with check (public.is_internal_staff());
drop policy if exists spares_remark_delete on public.spares_remark;
create policy spares_remark_delete on public.spares_remark
  for delete using (public.is_internal_staff());
grant select, insert, update, delete on public.spares_remark to authenticated;

-- Rate-limit counter for the vendor-code-auth Edge Function (public,
-- pre-login sign-in via vendor_code+password instead of email). Service-
-- role only -- RLS is enabled with deliberately NO policies at all, so
-- neither anon nor an authenticated client can ever read/write this
-- through the normal Supabase client; only the Edge Function's
-- service_role key (which bypasses RLS entirely) touches it. 10 failed
-- attempts within a window locks that vendor_code out for 15 minutes --
-- see vendor-code-auth/index.ts for the actual logic.
create table if not exists public.vendor_login_attempts (
  vendor_code text primary key,
  failed_count int not null default 0,
  locked_until timestamptz
);
alter table public.vendor_login_attempts enable row level security;

-- ---------------------------------------------------------------------
-- support_tickets — the vendor portal's "Raise a Ticket" screen. A
-- vendor-raised issue (PO/payment/dispatch/other), visible to the vendor
-- who raised it and to internal staff, who triage it from the admin
-- console's own Tickets screen. Written directly by the app through RLS,
-- same discipline as po_invoice_uploads -- nothing here is synced from
-- an external system.
-- ---------------------------------------------------------------------
create table if not exists public.support_tickets (
  id bigint generated always as identity primary key,
  vendor_code text not null,
  vendor_name text,          -- denormalized display name at creation time
  category text not null check (category in ('po_issue', 'payment_issue', 'dispatch_issue', 'other', 'po_request')),
  po_code text references public.purchase_orders(po_code) on delete set null,  -- optional
  subject text not null,
  description text not null,
  status text not null default 'open' check (status in ('open', 'in_progress', 'resolved')),
  created_by uuid references auth.users(id) on delete set null,
  created_by_name text,      -- denormalized submitter display name
  admin_response text,       -- staff's reply, visible to the vendor who raised it
  responded_by_name text,
  resolved_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- support_tickets already existed before 'po_request' (the Request PO
-- button on the vendor's PO Tracking page) was added as a category, so
-- "create table if not exists" above won't retroactively widen it on an
-- already-deployed database -- this does, and is a no-op if already there.
alter table public.support_tickets drop constraint if exists support_tickets_category_check;
alter table public.support_tickets add constraint support_tickets_category_check
  check (category in ('po_issue', 'payment_issue', 'dispatch_issue', 'other', 'po_request'));

create index if not exists support_tickets_vendor_code_idx on public.support_tickets(vendor_code);
create index if not exists support_tickets_status_idx on public.support_tickets(status);

alter table public.support_tickets enable row level security;

drop policy if exists support_tickets_select on public.support_tickets;
create policy support_tickets_select on public.support_tickets
  for select
  using (
    public.is_internal_staff()
    or vendor_code = (select p.vendor_code from public.profiles p where p.id = auth.uid())
  );

-- A vendor can only raise a ticket tagged with their own vendor_code, and
-- if it references a PO, that PO must actually belong to the same
-- vendor_code -- same discipline as po_invoice_uploads_insert. An admin
-- can raise one on behalf of any vendor.
drop policy if exists support_tickets_insert on public.support_tickets;
create policy support_tickets_insert on public.support_tickets
  for insert
  with check (
    (
      po_code is null
      or exists (
        select 1 from public.purchase_orders po
        where po.po_code = support_tickets.po_code and po.vendor_code = support_tickets.vendor_code
      )
    )
    and (
      public.is_internal_staff()
      or vendor_code = (select p.vendor_code from public.profiles p where p.id = auth.uid())
    )
  );

-- Only internal staff triage a ticket (status/response) -- the vendor who
-- raised it can read updates but doesn't edit the ticket itself.
drop policy if exists support_tickets_update on public.support_tickets;
create policy support_tickets_update on public.support_tickets
  for update
  using (public.is_internal_staff())
  with check (public.is_internal_staff());

-- Removed 2026-10-05 (Kalrav): a new PO used to auto-raise a 'po_request'
-- ticket the moment it landed, as a standing reminder for staff to email
-- the vendor a copy. The vendor's own "Request PO" button on PO Tracking
-- (which created the exact same kind of ticket, just vendor-initiated) is
-- also removed as of this change -- vendors now only raise a ticket
-- through the normal Raise a Ticket screen, when they actually need one.
-- Historical 'po_request' tickets from before this change are untouched
-- and still readable/filterable (the support_tickets category check
-- constraint and ticketCategoryLabel()'s "PO request" label both stay).
-- Explicit drops, not a plain deletion from this file, so an
-- already-applied database converges on re-run, per this schema's
-- idempotency contract.
drop trigger if exists trg_queue_po_request_ticket on public.purchase_orders;
drop function if exists public.queue_po_request_ticket();
-- ---------------------------------------------------------------------

-- Logistics Health Card › SLA Adherence for Spares / Refresh -- added 2026-10-05.
-- One row per (product, order week, tier). tier: 'pan' | 'top5' (Mumbai, Delhi,
-- Bangalore, Hyderabad, Kolkata) | 'next4' (Chennai, Pune, Ahmedabad, Lucknow) |
-- 'other'. Delivered orders only; cancelled/RTO excluded. orders/on_time = on time
-- by the query's own promise (spares: Jarvis 578703, refresh: 579905). tat_sum/tat_n
-- = delivery days (spares: 578703 DELIVERY_TAT; refresh: 508892 DELIVERY_DAYS).
-- Written only from the VPN-side sync (~/.claude/scripts/sla_portal/).
create table if not exists public.health_sla_kit_weekly (
  id bigserial primary key,
  product text not null,
  week_start date not null,
  tier text not null,
  week_no int,
  orders int not null default 0,
  on_time int not null default 0,
  tat_sum numeric not null default 0,
  tat_n int not null default 0,
  synced_at timestamptz not null default now(),
  unique (product, week_start, tier)
);
alter table public.health_sla_kit_weekly enable row level security;
drop policy if exists health_sla_kit_weekly_select on public.health_sla_kit_weekly;
create policy health_sla_kit_weekly_select on public.health_sla_kit_weekly
  for select using (public.is_internal_staff());
-- ---------------------------------------------------------------------

-- ---------------------------------------------------------------------
-- invoice_vendor_requests -- added 2026-10-06. Admin console › PO Tracking ›
-- GRN pending: when an uploaded invoice's qty is more than the warehouse has
-- GRN'd, the team asks the vendor either for a credit note or for a corrected
-- invoice. The vendor sees it (login pop-up, Payments badge, highlighted row)
-- and answers through the existing uploads -- so this table is staff-write,
-- vendor-read, and is never written by the vendor. "Answered" is derived, not
-- stored: a credit_note request is answered once that upload's
-- credit_note_uploaded_at is after requested_at; a reupload_invoice request
-- once any newer po_invoice_uploads row exists on the same PO (see
-- vendorRequests.js). status only records the team withdrawing a request.
-- Its own table rather than columns on po_invoice_uploads, because that
-- table's vendor-matching credit-note UPDATE policy would otherwise let a
-- vendor write staff-only columns on their own rows.
-- ---------------------------------------------------------------------
create table if not exists public.invoice_vendor_requests (
  id bigint generated always as identity primary key,
  upload_id bigint not null references public.po_invoice_uploads(id) on delete cascade,
  po_code text not null references public.purchase_orders(po_code) on delete cascade,
  vendor_code text not null,  -- denormalized from the upload, for a join-free RLS check
  kind text not null check (kind in ('credit_note', 'reupload_invoice')),
  note text,                  -- the team's message to the vendor
  status text not null default 'active' check (status in ('active', 'withdrawn')),
  requested_by uuid references auth.users(id) on delete set null,
  requested_by_name text,
  requested_at timestamptz not null default now(),
  withdrawn_at timestamptz,
  withdrawn_by_name text
);
create index if not exists invoice_vendor_requests_vendor_code_idx on public.invoice_vendor_requests(vendor_code);
create index if not exists invoice_vendor_requests_upload_id_idx on public.invoice_vendor_requests(upload_id);

alter table public.invoice_vendor_requests enable row level security;

drop policy if exists invoice_vendor_requests_select on public.invoice_vendor_requests;
create policy invoice_vendor_requests_select on public.invoice_vendor_requests
  for select
  using (
    (select public.is_internal_staff())
    or vendor_code = (select p.vendor_code from public.profiles p where p.id = (select auth.uid()))
  );

-- Staff only, recorded as themselves, and the request must point at a real
-- upload with the same PO and vendor it claims -- so a request can never be
-- made to show up on the wrong vendor's side.
drop policy if exists invoice_vendor_requests_insert on public.invoice_vendor_requests;
create policy invoice_vendor_requests_insert on public.invoice_vendor_requests
  for insert
  with check (
    (select public.is_internal_staff())
    and requested_by = (select auth.uid())
    and exists (
      select 1 from public.po_invoice_uploads u
      where u.id = invoice_vendor_requests.upload_id
        and u.po_code = invoice_vendor_requests.po_code
        and u.vendor_code = invoice_vendor_requests.vendor_code
    )
  );

-- Withdrawing a request is the only edit, and only staff make it.
drop policy if exists invoice_vendor_requests_update on public.invoice_vendor_requests;
create policy invoice_vendor_requests_update on public.invoice_vendor_requests
  for update
  using ((select public.is_internal_staff()))
  with check ((select public.is_internal_staff()));

-- ---------------------------------------------------------------------
-- po_close_log -- added 2026-10-06. Admin console › PO Tracking › Awaiting supply:
-- "Close PO" closes a purchase order in Uniware itself (close-uniware-po Edge Function,
-- Uniware's Close Purchase Order API). One row per attempt that reached Uniware, with the
-- team's reason -- the reason/note live only here; Uniware's close API takes none.
-- successful: true = closed, false = Uniware refused (uniware_message says why),
-- null = no response (timeout/network -- outcome unknown until the next PO sync).
-- Written only by that function (service_role); internal staff can read it.
-- ---------------------------------------------------------------------
create table if not exists public.po_close_log (
  id bigint generated always as identity primary key,
  po_code text not null references public.purchase_orders(po_code) on delete cascade,
  vendor_code text not null,
  facility text not null,
  reason text not null check (reason in ('vendor_cannot_supply', 'duplicate_po', 'no_longer_needed', 'raised_in_error', 'other')),
  note text,
  previous_status text,
  new_status text,
  successful boolean,
  uniware_message text,
  closed_by uuid references auth.users(id) on delete set null,
  closed_by_name text,
  created_at timestamptz not null default now()
);
create index if not exists po_close_log_po_code_idx on public.po_close_log(po_code);

alter table public.po_close_log enable row level security;

drop policy if exists po_close_log_select on public.po_close_log;
create policy po_close_log_select on public.po_close_log
  for select using ((select public.is_internal_staff()));

-- invoice_vendor_requests: 'dummy_po_invoice' -- added 2026-10-06. When an invoice covers more
-- than its PO could hold (e.g. PUHY/PO2627/0432 ordered 116, invoiced and received 120), the
-- team raises an extra "dummy" PO in Uniware for the difference (PUHY/PO2627/0562, 4 units) to
-- GRN it, then asks the vendor to upload the invoice for that dummy PO. target_po_code is the
-- dummy PO; answered once it has any invoice uploaded (useVendorRequests.js).
alter table public.invoice_vendor_requests
  add column if not exists target_po_code text references public.purchase_orders(po_code) on delete cascade;
alter table public.invoice_vendor_requests drop constraint if exists invoice_vendor_requests_kind_check;
alter table public.invoice_vendor_requests add constraint invoice_vendor_requests_kind_check
  check (kind in ('credit_note', 'reupload_invoice', 'dummy_po_invoice'));
alter table public.invoice_vendor_requests drop constraint if exists invoice_vendor_requests_target_check;
alter table public.invoice_vendor_requests add constraint invoice_vendor_requests_target_check
  check ((kind = 'dummy_po_invoice') = (target_po_code is not null));

-- Same insert rule as before, plus: a dummy PO must be another PO of the same vendor.
drop policy if exists invoice_vendor_requests_insert on public.invoice_vendor_requests;
create policy invoice_vendor_requests_insert on public.invoice_vendor_requests
  for insert
  with check (
    (select public.is_internal_staff())
    and requested_by = (select auth.uid())
    and exists (
      select 1 from public.po_invoice_uploads u
      where u.id = invoice_vendor_requests.upload_id
        and u.po_code = invoice_vendor_requests.po_code
        and u.vendor_code = invoice_vendor_requests.vendor_code
    )
    and (
      target_po_code is null
      or exists (
        select 1 from public.purchase_orders t
        where t.po_code = invoice_vendor_requests.target_po_code
          and t.vendor_code = invoice_vendor_requests.vendor_code
          and t.po_code <> invoice_vendor_requests.po_code
      )
    )
  );

-- ---------------------------------------------------------------------
-- grn_finance_handoffs -- added 2026-10-06. Admin PO Tracking › GRN pending › Change stage ›
-- "Move to Finance": ops hands a short-GRN'd invoice to Finance instead of the vendor.
-- Finance (Action Required › From Ops · GRN) either approves it -- status 'approved', the
-- invoice joins Ready to book -- or returns it with a comment -- status 'returned', the PO
-- goes back to GRN pending showing that comment. The latest row per upload is what counts.
-- Staff-only both ways; the vendor never sees these.
-- ---------------------------------------------------------------------
create table if not exists public.grn_finance_handoffs (
  id bigint generated always as identity primary key,
  upload_id bigint not null references public.po_invoice_uploads(id) on delete cascade,
  po_code text not null references public.purchase_orders(po_code) on delete cascade,
  vendor_code text not null,
  ops_note text,
  status text not null default 'with_finance' check (status in ('with_finance', 'approved', 'returned')),
  sent_by uuid references auth.users(id) on delete set null,
  sent_by_name text,
  sent_at timestamptz not null default now(),
  finance_comment text,
  decided_by uuid references auth.users(id) on delete set null,
  decided_by_name text,
  decided_at timestamptz
);
create index if not exists grn_finance_handoffs_upload_id_idx on public.grn_finance_handoffs(upload_id);

alter table public.grn_finance_handoffs enable row level security;

drop policy if exists grn_finance_handoffs_select on public.grn_finance_handoffs;
create policy grn_finance_handoffs_select on public.grn_finance_handoffs
  for select using ((select public.is_internal_staff()));

drop policy if exists grn_finance_handoffs_insert on public.grn_finance_handoffs;
create policy grn_finance_handoffs_insert on public.grn_finance_handoffs
  for insert
  with check (
    (select public.is_internal_staff())
    and sent_by = (select auth.uid())
    and exists (
      select 1 from public.po_invoice_uploads u
      where u.id = grn_finance_handoffs.upload_id
        and u.po_code = grn_finance_handoffs.po_code
        and u.vendor_code = grn_finance_handoffs.vendor_code
    )
  );

-- Finance's decision (approve / return with comment) is the only edit.
drop policy if exists grn_finance_handoffs_update on public.grn_finance_handoffs;
create policy grn_finance_handoffs_update on public.grn_finance_handoffs
  for update
  using ((select public.is_internal_staff()))
  with check ((select public.is_internal_staff()) and (decided_by is null or decided_by = (select auth.uid())));

-- po_invoice_uploads: several invoices in one PDF -- added 2026-10-06. check-invoice-match now
-- reads every invoice in an uploaded file; the first stays on the file's own row, each extra
-- one gets its own row sharing the same storage_path (parent_upload_id -> the file's row,
-- invoice_index = its position in the file). Deleting the file's row removes the split-out
-- rows with it. storage_path is therefore unique per FILE row only, not per row.
alter table public.po_invoice_uploads
  add column if not exists parent_upload_id bigint references public.po_invoice_uploads(id) on delete cascade;
alter table public.po_invoice_uploads add column if not exists invoice_index integer;
do $$
declare c text;
begin
  for c in
    select con.conname from pg_constraint con
    join pg_attribute a on a.attrelid = con.conrelid and a.attnum = any(con.conkey)
    where con.conrelid = 'public.po_invoice_uploads'::regclass and con.contype = 'u' and a.attname = 'storage_path'
  loop
    execute format('alter table public.po_invoice_uploads drop constraint %I', c);
  end loop;
end $$;
create unique index if not exists po_invoice_uploads_file_storage_path_idx
  on public.po_invoice_uploads(storage_path) where parent_upload_id is null;
create index if not exists po_invoice_uploads_parent_idx on public.po_invoice_uploads(parent_upload_id);

-- po_invoice_uploads.match_status gains 'wrong_po' -- added 2026-10-06. check-invoice-match sets it
-- when none of the PO numbers printed on the invoice is the PO it was uploaded on (compared on
-- the PO number, so a swapped city prefix still counts as the same PO). Not a credit-note case:
-- the invoice isn't accepted on this PO and the vendor is asked to upload the correct one.
do $$
declare c text;
begin
  for c in
    select con.conname from pg_constraint con
    join pg_attribute a on a.attrelid = con.conrelid and a.attnum = any(con.conkey)
    where con.conrelid = 'public.po_invoice_uploads'::regclass and con.contype = 'c' and a.attname = 'match_status'
  loop
    execute format('alter table public.po_invoice_uploads drop constraint %I', c);
  end loop;
end $$;
alter table public.po_invoice_uploads add constraint po_invoice_uploads_match_status_check
  check (match_status in ('pending', 'matched', 'mismatch', 'needs_review', 'error', 'wrong_po'));

-- ---------------------------------------------------------------------
-- health_sales_monthly — Health Card › 4.1 Net sales by SKU, month-over-month.
-- Native RO net sales (India, net of returns) per SKU x calendar month, from
-- the same Jarvis SQL as the Native Freight & Dispatch console's Sales tab
-- (product_order__d2c_sales_creation_date__view, 9 RO sku_ids). Written by
-- scripts/sync_health_sales.py on a VPN laptop (Jarvis is VPN-gated, so not
-- GitHub Actions); each run replaces the last 6 months. Added 2026-10-22.
-- ---------------------------------------------------------------------
create table if not exists public.health_sales_monthly (
  month_start date not null,
  sku_id text not null,
  sku text not null,          -- display name: M0, M1 AS, M2 Pro ...
  net_sales numeric not null default 0,
  synced_at timestamptz not null default now(),
  primary key (month_start, sku_id)
);
alter table public.health_sales_monthly enable row level security;
drop policy if exists health_sales_monthly_select on public.health_sales_monthly;
create policy health_sales_monthly_select on public.health_sales_monthly
  for select using (public.is_internal_staff());

-- =======================================================================
-- Spares Projections (BETA) -- added 2026-10-23. Per-vendor, per-SKU order
-- projections for the next 3 months (the numbers the spares-vendor-order-mailer
-- emails vendors), shown in Spares > Projections.
--
-- INTERNAL ONLY while the logic is being tuned: readable by admin / management /
-- operations (the same roles that see the Spares tab). Vendors, finance and anon
-- get zero rows even through the API. Written only by the sync jobs via
-- service_role -- deliberately no INSERT/UPDATE/DELETE policy for authenticated.
--
-- spares_forecast_demand  <- scripts/sync_spares_forecast_demand.py, from the monthly
--                            VPN-laptop forecast_spares run (Jarvis is VPN-gated).
--                            5 forecast months of SKU-total demand per SKU.
-- spares_projection       <- scripts/sync_spares_projection.py (GitHub Actions): applies
--                            the coverage rules to that demand + live stock, in-transit
--                            and vendor mapping. Wholesale-replaced each run.
-- =======================================================================
create or replace function public.can_view_spares_projection()
returns boolean
language sql
security definer
set search_path = public
stable
as $$
  select exists (
    select 1 from public.profiles
    where id = auth.uid() and role in ('admin', 'management', 'operations')
  );
$$;

create table if not exists public.spares_forecast_demand (
  sku text not null,
  month_start date not null,
  demand numeric not null default 0,
  mover_class text,                    -- HIGH / SLOW
  demand_driver text not null default 'order'
    check (demand_driver in ('order', 'refresh', 'ik')),
  bom_vendor text,                     -- vendor from refresh_bom.csv / ik_bom.csv (fallback only)
  forecast_asof date not null,         -- the forecast run's as-of date
  synced_at timestamptz not null default now(),
  primary key (sku, month_start)
);
alter table public.spares_forecast_demand enable row level security;
drop policy if exists spares_forecast_demand_select on public.spares_forecast_demand;
create policy spares_forecast_demand_select on public.spares_forecast_demand
  for select using (public.can_view_spares_projection());

create table if not exists public.spares_projection (
  sku text not null,
  month_start date not null,           -- the 3 projection months
  vendor text,                         -- null = unassigned (shown as "Unassigned")
  order_qty integer not null default 0,
  demand numeric not null default 0,   -- this month's forecast demand (internal; UI may hide)
  on_hand numeric not null default 0,  -- starting cover inputs, same for all 3 months of a SKU
  in_transit numeric not null default 0,
  rule text not null default 'rolling_coverage'
    check (rule in ('rolling_coverage', 'net_against_cover')),
  demand_driver text not null default 'order',
  forecast_asof date,
  computed_at timestamptz not null default now(),
  primary key (sku, month_start)
);
alter table public.spares_projection enable row level security;
drop policy if exists spares_projection_select on public.spares_projection;
create policy spares_projection_select on public.spares_projection
  for select using (public.can_view_spares_projection());
create index if not exists spares_projection_vendor_idx on public.spares_projection (vendor);

-- SLA > Trends > On-Time Delivery: facility + city breakdown -- added 2026-12-17.
-- One row per (product, week, dim, dim_key). product: ro | locks | spares | refresh.
-- dim: 'facility' (dispatch warehouse code; 'UNASSIGNED' = not dispatched yet) or 'city'
-- (delivery city). week_start is the PROMISED-delivery week for ro/locks and the ORDER week for
-- spares/refresh -- the same bucketing as the existing overall on-time metric
-- (sla_trend_weekly / health_sla_kit_weekly), which these rows sum to. Counts only; the portal
-- derives on-time % = on_time / delivered. open_no_promise (ro/locks): undelivered orders with no
-- promised date yet, bucketed by order week. Written only by scripts/sync_sla_otd_breakdown.py
-- from a VPN laptop (Jarvis is IP-gated). Safe to re-run.
create table if not exists public.sla_otd_breakdown_weekly (
  id bigserial primary key,
  product text not null,
  week_start date not null,
  week_no int,
  dim text not null check (dim in ('facility', 'city')),
  dim_key text not null,
  delivered int not null default 0,
  on_time int not null default 0,
  open_not_due int not null default 0,
  open_overdue int not null default 0,
  open_no_promise int not null default 0,
  synced_at timestamptz not null default now(),
  unique (product, week_start, dim, dim_key)
);
create index if not exists idx_sla_otd_breakdown_week on public.sla_otd_breakdown_weekly (product, week_start);

alter table public.sla_otd_breakdown_weekly enable row level security;
drop policy if exists sla_otd_breakdown_weekly_select on public.sla_otd_breakdown_weekly;
create policy sla_otd_breakdown_weekly_select on public.sla_otd_breakdown_weekly
  for select using (public.is_internal_staff());

-- ---------------------------------------------------------------------------
-- SLA > Trends > On-Time Delivery > "Delivery city summary" (added 2026-12-28).
-- One row per (product, week, delivery city, days late): delay_days 0 = delivered on time,
-- 1..14 = that many days after the promise, 15 = 15 or more. orders = delivered orders in that cell,
-- counted with the same rules as sla_otd_breakdown_weekly (so per city/week they sum to its
-- delivered / on_time). Written by scripts/sync_sla_otd_breakdown.py.
-- ---------------------------------------------------------------------------
create table if not exists public.sla_otd_city_delay_weekly (
  id bigserial primary key,
  product text not null,
  week_start date not null,
  city text not null,
  delay_days int not null check (delay_days between 0 and 15),
  orders int not null default 0,
  synced_at timestamptz not null default now(),
  unique (product, week_start, city, delay_days)
);
create index if not exists idx_sla_otd_city_delay_week on public.sla_otd_city_delay_weekly (product, week_start);

alter table public.sla_otd_city_delay_weekly enable row level security;
drop policy if exists sla_otd_city_delay_weekly_select on public.sla_otd_city_delay_weekly;
create policy sla_otd_city_delay_weekly_select on public.sla_otd_city_delay_weekly
  for select using (public.is_internal_staff());

-- ---------------------------------------------------------------------------
-- SLA > Trends > On-Time Delivery > Delivery city summary > order list (added 2026-12-28).
-- One row per delivered order line behind sla_otd_city_delay_weekly's counts (RO/Locks = docket-SKU
-- line, Spares/Refresh = order). delay_days is exact (0 = on time). `line` numbers repeats of the same
-- order/docket/sku so the key is unique. Written by scripts/sync_sla_otd_breakdown.py.
-- ---------------------------------------------------------------------------
create table if not exists public.sla_otd_city_orders (
  id bigserial primary key,
  product text not null,
  week_start date not null,
  city text not null,
  order_id text not null default '',
  docket_no text not null default '',
  sku text not null default '',
  line int not null default 1,
  lsp text not null default '',
  facility text,
  created_on date,
  promised_on date,
  delivered_on date,
  delay_days int not null default 0,
  synced_at timestamptz not null default now(),
  unique (product, week_start, order_id, docket_no, sku, line)
);
create index if not exists idx_sla_otd_city_orders_lookup on public.sla_otd_city_orders (product, city, week_start);

alter table public.sla_otd_city_orders enable row level security;
drop policy if exists sla_otd_city_orders_select on public.sla_otd_city_orders;
create policy sla_otd_city_orders_select on public.sla_otd_city_orders
  for select using (public.is_internal_staff());
