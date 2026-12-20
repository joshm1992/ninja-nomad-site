-- =====================================================================
-- Ninja Nomad member database, v0.1 (draft, Dec 20 2026)
-- Target: PostgreSQL 15+ (Supabase-compatible). Logins: Auth0. Payments: Stripe.
-- Stripe stays the source of truth for money; these tables mirror it via webhooks.
-- Money is stored in US cents (integer). Times are timestamptz (UTC).
-- =====================================================================

create extension if not exists pgcrypto;
create extension if not exists citext;

-- ---------- auth helpers (Supabase provides auth.jwt(); stub for local runs) ----------
create schema if not exists auth;
-- On Supabase auth.jwt() already exists, so this only creates it when missing (local testing).
do $do$ begin
  if to_regprocedure('auth.jwt()') is null then
    create function auth.jwt() returns jsonb language sql stable as $f$
      select coalesce(nullif(current_setting('request.jwt.claims', true), ''), '{}')::jsonb
    $f$;
  end if;
end $do$;

create schema if not exists nn;
set search_path = nn, public;

-- ---------- enums ----------
create type member_status   as enum ('lead','onboarding','pending_1583','active','past_due','cancelled');
create type billing_interval as enum ('quarter','year');
create type relationship    as enum ('spouse','partner','other_adult','child');
create type invite_status   as enum ('not_sent','invited','accepted','removed');
create type entity_type     as enum ('llc','corporation','partnership','trust','estate','other');
create type mail_tier       as enum ('bronze','silver','gold','unlimited');
create type address_kind    as enum ('last_permanent','forwarding','emergency_contact');
create type doc_role        as enum ('photo_id','address_id');
create type form1583_status as enum ('draft','ready_to_sign','notary_in_progress','notarized','sent_to_mail_center','approved','rejected');
create type notary_method   as enum ('online','in_person');
create type mail_location   as enum ('residential_home','mail_center');
create type mail_status     as enum ('received','scan_requested','scanned','forward_requested','forwarded','shred_requested','shredded','picked_up','held');
create type vehicle_type    as enum ('car','motorcycle','rv_trailer','boat');
create type vehicle_status  as enum ('draft','forms_ready','awaiting_inspection','at_tax_collector','registered');

-- ---------- catalog: plans and priced extras (one place to change prices) ----------
create table plans (
  code              text primary key,              -- quarterly | yearly | founder
  name              text not null,
  interval          billing_interval not null,
  monthly_rate_cents int not null,                 -- shown on site as $/mo
  billed_cents      int not null,                  -- charged each interval
  deposit_cents     int,                           -- founders only
  included_mail_tier mail_tier not null default 'bronze',
  max_seats         int,                           -- founders: 10
  min_term_months   int not null default 12,
  stripe_price_id   text,
  active            boolean not null default true
);

create table catalog_items (
  code          text primary key,
  name          text not null,
  kind          text not null check (kind in ('recurring','one_time','per_use')),
  price_cents   int,                               -- null when price comes from a rule
  pct_of_plan   numeric(5,2),                      -- e.g. 50.00 for extra adult
  provisional   boolean not null default false,    -- Josh may still change it
  notes         text,
  stripe_price_id text,
  active        boolean not null default true
);

-- ---------- residential homes (domicile addresses). Street is staff-only. ----------
create table properties (
  id            uuid primary key default gen_random_uuid(),
  nickname      text not null,                     -- internal label, never shown publicly
  street        text not null,
  city          text not null,
  state         text not null default 'FL',
  zip           text not null,
  county        text not null,
  member_cap    int  not null,                     -- capped members per home
  package_hold_days int not null default 45,
  active        boolean not null default true
);

-- ---------- members ----------
create table members (
  id                 uuid primary key default gen_random_uuid(),
  member_no          int generated always as identity unique,   -- NN-1001 style
  auth0_sub          text unique,                  -- Auth0 user id (google-oauth2|..., auth0|...)
  email              citext not null unique,
  first_name         text,
  middle_name        text,
  last_name          text,
  phone_e164         text,
  citizenship        char(2) default 'US',
  status             member_status not null default 'lead',
  property_id        uuid references properties(id),
  unit_label         text,                         -- unit/suite on the home address, if any
  referral_code      text unique,
  referred_by        uuid references members(id),
  stripe_customer_id text unique,
  intercom_user_id   text,
  whatsapp_opt_in    boolean not null default true,
  auto_open_scan     boolean not null default false,
  created_at         timestamptz not null default now(),
  activated_at       timestamptz,
  cancelled_at       timestamptz
);

-- Onboarding questionnaire answers (steps 1-3, 14-16)
create table onboarding_answers (
  member_id          uuid primary key references members(id) on delete cascade,
  over_183_days_state char(2),                     -- null = no
  prior_state        char(2),                      -- tax estimator state
  filing_status      text check (filing_status in ('single','married_joint')),
  est_income_cents   bigint,
  est_tax_saved_cents bigint,
  persona            text,                         -- nomad, expat, moving_abroad, retired_abroad, rver_sailor, other
  persona_other      text,
  goals              text[],                       -- taxes, us_ties, mail, privacy, business, other
  heard_from         text,
  completed_at       timestamptz
);

create table member_addresses (
  id           uuid primary key default gen_random_uuid(),
  member_id    uuid not null references members(id) on delete cascade,
  kind         address_kind not null,
  contact_name text,                               -- emergency contact name
  contact_phone text,
  line1 text, line2 text, city text, region text, postal_code text,
  country      char(2) not null default 'US',
  created_at   timestamptz not null default now()
);

create table aliases (
  id        uuid primary key default gen_random_uuid(),
  member_id uuid not null references members(id) on delete cascade,
  full_name text not null
);

-- Spouse/partner/other adults and children on the membership
create table household_members (
  id            uuid primary key default gen_random_uuid(),
  member_id     uuid not null references members(id) on delete cascade,
  relationship  relationship not null,
  first_name    text not null,
  last_name     text not null,
  email         citext,                            -- adults only
  date_of_birth date,                              -- children only
  invite        invite_status not null default 'not_sent',
  is_billable   boolean not null default false,    -- 3rd+ adult or 3rd+ child
  created_at    timestamptz not null default now(),
  check (relationship <> 'child' or date_of_birth is not null)
);

-- Businesses, trusts and estates receiving mail (1 included, then $15/mo)
create table entities (
  id                 uuid primary key default gen_random_uuid(),
  member_id          uuid not null references members(id) on delete cascade,
  type               entity_type not null,
  legal_name         text not null,
  purpose            text,
  phone_e164         text,
  formation_state    char(2),
  formation_county   text,
  will_form_in_fl    boolean not null default false,
  registered_agent   boolean not null default false,   -- Florida entities only
  is_billable        boolean not null default false,
  created_at         timestamptz not null default now(),
  check (not registered_agent or formation_state = 'FL' or will_form_in_fl)
);

-- ---------- billing mirror (Stripe is the truth) ----------
create table subscriptions (
  id                     uuid primary key default gen_random_uuid(),
  member_id              uuid not null references members(id) on delete cascade,
  plan_code              text not null references plans(code),
  stripe_subscription_id text unique,
  status                 text not null,              -- trialing, active, past_due, canceled (Stripe values)
  founder_payment        text check (founder_payment in ('deposit','full_year')),
  price_locked           boolean not null default false,   -- founders who paid full year upfront
  mail_tier              mail_tier not null default 'bronze',
  started_at             timestamptz not null,
  commitment_ends_at     timestamptz not null,
  current_period_end     timestamptz,
  cancel_at              timestamptz,
  check (founder_payment is null or plan_code = 'founder'),
  check (not price_locked or founder_payment = 'full_year')
);
create unique index one_live_sub_per_member on subscriptions(member_id) where status <> 'canceled';

create table subscription_items (
  id              uuid primary key default gen_random_uuid(),
  subscription_id uuid not null references subscriptions(id) on delete cascade,
  item_code       text not null references catalog_items(code),
  quantity        int not null default 1 check (quantity > 0),
  unit_cents      int not null,                     -- price at time of purchase
  stripe_item_id  text
);

-- One-time and per-use charges: lease, playbook, router, notary session, deposit
create table charges (
  id                 uuid primary key default gen_random_uuid(),
  member_id          uuid not null references members(id) on delete cascade,
  item_code          text references catalog_items(code),
  description        text not null,
  amount_cents       int not null,
  status             text not null default 'paid' check (status in ('pending','paid','refunded','failed')),
  stripe_payment_intent text,
  created_at         timestamptz not null default now()
);

create table referrals (
  id               uuid primary key default gen_random_uuid(),
  referrer_id      uuid not null references members(id),
  referred_id      uuid unique references members(id),
  referred_email   citext,
  reward           text not null default 'free_month',
  status           text not null default 'pending' check (status in ('pending','earned','applied','void')),
  created_at       timestamptz not null default now()
);

-- ---------- Private mailbox at Anytime Mailbox Tampa ----------
create table mailboxes (
  id            uuid primary key default gen_random_uuid(),
  member_id     uuid not null unique references members(id) on delete cascade,
  provider      text not null default 'Anytime Mailbox',
  location_name text not null default 'Tampa - Florida Ave',
  pmb_number    text unique,
  tier          mail_tier not null default 'bronze',
  opened_at     date
);

create table mail_items (
  id            uuid primary key default gen_random_uuid(),
  member_id     uuid not null references members(id) on delete cascade,
  recipient     text not null,                      -- name on the envelope
  sender        text,
  is_package    boolean not null default false,
  location      mail_location not null,
  status        mail_status not null default 'received',
  received_at   timestamptz not null default now(),
  hold_until    date,                               -- packages at home: received + 45 days
  scan_path     text,                               -- storage key, private bucket
  tracking_no   text,
  notes         text
);

-- ---------- Identity documents (sensitive) ----------
-- Full ID numbers are encrypted with pgcrypto using a key kept OUTSIDE the database
-- (Supabase Vault / env secret). Staff screens show only last4.
create table identity_documents (
  id               uuid primary key default gen_random_uuid(),
  member_id        uuid not null references members(id) on delete cascade,
  household_id     uuid references household_members(id) on delete cascade, -- null = the member
  role             doc_role not null,
  doc_type         text not null,                    -- drivers_license, passport, lease, voter_card...
  number_encrypted bytea,
  number_last4     text,
  issuer           text,
  expires_on       date,
  file_path        text,                              -- private storage key, never a public URL
  created_at       timestamptz not null default now(),
  check (doc_type = 'naturalization_certificate' or role = 'address_id' or expires_on is not null)
);

create table form_1583 (
  id                uuid primary key default gen_random_uuid(),
  member_id         uuid not null references members(id) on delete cascade,
  household_id      uuid references household_members(id),
  photo_id_doc      uuid references identity_documents(id),
  address_id_doc    uuid references identity_documents(id),
  uses_our_lease_as_address_id boolean not null default false,
  entity_ids        uuid[] not null default '{}',
  status            form1583_status not null default 'draft',
  notary            notary_method,
  notary_provider   text,                             -- e.g. Proof (not chosen yet)
  notary_session_id text,
  notarized_at      timestamptz,
  pdf_path          text,
  updated_at        timestamptz not null default now()
);

-- Lease, Declaration of Domicile, membership letter, utility bill, IRS 8822, HSMV forms...
create table documents (
  id          uuid primary key default gen_random_uuid(),
  member_id   uuid not null references members(id) on delete cascade,
  vehicle_id  uuid,
  kind        text not null,
  status      text not null default 'not_started' check (status in ('not_started','in_progress','ready','signed','filed')),
  file_path   text,
  issued_at   timestamptz,
  valid_until date
);

-- ---------- Vehicles (Florida title + registration help) ----------
create table vehicles (
  id               uuid primary key default gen_random_uuid(),
  member_id        uuid not null references members(id) on delete cascade,
  type             vehicle_type not null,
  make text, model text, year int, color text, color2 text,
  vin_or_hin       text,
  title_number     text,
  title_kind       text check (title_kind in ('out_of_state','fl_transfer','first_title')),
  prior_state      char(2),
  has_lien         boolean not null default false,
  odometer         int,
  status           vehicle_status not null default 'draft',
  wizard_answers   jsonb not null default '{}',      -- full answers, used to prefill HSMV 82040/82042/82053
  created_at       timestamptz not null default now()
);
alter table documents add foreign key (vehicle_id) references vehicles(id) on delete cascade;

-- ---------- To-do list (portal checklist) ----------
create table member_tasks (
  member_id  uuid not null references members(id) on delete cascade,
  code       text not null,         -- form_1583, drivers_license, voter_registration, vehicles, ...
  title      text not null,
  sort       int not null,
  done_at    timestamptz,
  primary key (member_id, code)
);

-- ---------- Audit log: who viewed or changed sensitive rows ----------
create table audit_log (
  id         bigint generated always as identity primary key,
  at         timestamptz not null default now(),
  actor      text not null default coalesce(auth.jwt()->>'sub','system'),
  action     text not null,
  table_name text not null,
  row_id     uuid,
  detail     jsonb
);

create or replace function log_change() returns trigger language plpgsql as $$
begin
  insert into nn.audit_log(action, table_name, row_id)
  values (lower(tg_op), tg_table_name, coalesce(new.id, old.id));
  return coalesce(new, old);
end $$;
create trigger audit_identity after insert or update or delete on identity_documents for each row execute function log_change();
create trigger audit_1583     after insert or update or delete on form_1583          for each row execute function log_change();

-- ---------- Business rules ----------
-- Founders: only 10 seats, ever.
create or replace function enforce_founder_cap() returns trigger language plpgsql as $$
declare taken int; cap int;
begin
  if new.plan_code = 'founder' then
    select max_seats into cap from nn.plans where code = 'founder';
    select count(*) into taken from nn.subscriptions where plan_code = 'founder' and id <> new.id;
    if taken >= cap then raise exception 'All % founding spots are taken', cap; end if;
  end if;
  return new;
end $$;
create trigger founder_cap before insert or update of plan_code on subscriptions for each row execute function enforce_founder_cap();

-- Home member cap
create or replace function enforce_home_cap() returns trigger language plpgsql as $$
declare taken int; cap int;
begin
  if new.property_id is not null and new.property_id is distinct from old.property_id then
    select member_cap into cap from nn.properties where id = new.property_id;
    select count(*) into taken from nn.members where property_id = new.property_id and status <> 'cancelled' and id <> new.id;
    if taken >= cap then raise exception 'This home is full (% members)', cap; end if;
  end if;
  return new;
end $$;
create trigger home_cap before insert or update of property_id on members for each row execute function enforce_home_cap();

-- Packages at the home are held 45 days
create or replace function set_hold_until() returns trigger language plpgsql as $$
begin
  if new.is_package and new.location = 'residential_home' and new.hold_until is null then
    new.hold_until := (new.received_at at time zone 'America/New_York')::date + 45;
  end if;
  return new;
end $$;
create trigger mail_hold before insert on mail_items for each row execute function set_hold_until();

-- Encrypt / reveal ID numbers (key passed in from the app server, never stored in the DB)
create or replace function encrypt_id(plain text, key text) returns bytea language sql as $$
  select pgp_sym_encrypt(plain, key)
$$;
create or replace function reveal_id(doc uuid, key text) returns text language plpgsql security definer as $$
declare out text;
begin
  if coalesce(auth.jwt()->>'role','') <> 'staff' then raise exception 'staff only'; end if;
  select pgp_sym_decrypt(number_encrypted, key) into out from nn.identity_documents where id = doc;
  insert into nn.audit_log(action, table_name, row_id) values ('reveal', 'identity_documents', doc);
  return out;
end $$;

-- ---------- Row-level security: members see only their own rows; staff see all ----------
create or replace function current_member_id() returns uuid language sql stable security definer as $$
  select id from nn.members where auth0_sub = auth.jwt()->>'sub'
$$;
create or replace function is_staff() returns boolean language sql stable as $$
  select coalesce(auth.jwt()->>'role','') = 'staff'
$$;

alter table members enable row level security;
create policy own_member on members using (is_staff() or id = current_member_id());

do $$
declare t text;
begin
  foreach t in array array['onboarding_answers','member_addresses','aliases','household_members','entities',
                           'subscriptions','charges','mailboxes','mail_items','identity_documents','form_1583',
                           'documents','vehicles','member_tasks']
  loop
    execute format('alter table nn.%I enable row level security', t);
    execute format('create policy own_rows on nn.%I using (nn.is_staff() or member_id = nn.current_member_id())', t);
  end loop;
end $$;
alter table subscription_items enable row level security;
create policy own_rows on subscription_items using (is_staff() or subscription_id in
  (select id from subscriptions where member_id = current_member_id()));
alter table properties enable row level security;
create policy staff_only on properties using (is_staff());   -- members get their address via member_home_address view
alter table audit_log enable row level security;
create policy staff_only on audit_log using (is_staff());
-- plans and catalog_items are public read (prices are on the site)

-- ---------- Views ----------
-- What a member sees for their own address
create view member_home_address with (security_invoker = false) as
  select m.id as member_id, p.street, m.unit_label, p.city, p.state, p.zip, p.county
  from members m join properties p on p.id = m.property_id
  where is_staff() or m.id = current_member_id();

-- Staff dashboard: one row per member
create view member_overview with (security_invoker = true) as
select m.member_no, m.id, m.first_name || ' ' || m.last_name as name, m.email, m.status,
       s.plan_code, pl.monthly_rate_cents,
       (select count(*) from household_members h where h.member_id = m.id and h.relationship <> 'child') as adults,
       (select count(*) from household_members h where h.member_id = m.id and h.relationship = 'child') as children,
       (select count(*) from entities e where e.member_id = m.id) as entities,
       (select count(*) from vehicles v where v.member_id = m.id) as vehicles,
       mb.pmb_number, mb.tier as mail_tier,
       (select f.status from form_1583 f where f.member_id = m.id and f.household_id is null order by updated_at desc limit 1) as form_1583,
       (select count(*) from member_tasks t where t.member_id = m.id and t.done_at is null) as open_tasks,
       s.commitment_ends_at
from members m
left join subscriptions s on s.member_id = m.id and s.status <> 'canceled'
left join plans pl on pl.code = s.plan_code
left join mailboxes mb on mb.member_id = m.id;

-- Founders left
create view founder_seats as
select p.max_seats, count(s.id) as taken, p.max_seats - count(s.id) as remaining
from plans p left join subscriptions s on s.plan_code = 'founder'
where p.code = 'founder' group by p.max_seats;

-- Monthly recurring revenue (plan + recurring add-ons), in cents
create view mrr as
select s.member_id,
       pl.monthly_rate_cents
       + coalesce(sum(si.unit_cents * si.quantity) filter (where ci.kind = 'recurring'), 0) as monthly_cents
from subscriptions s
join plans pl on pl.code = s.plan_code
left join subscription_items si on si.subscription_id = s.id
left join catalog_items ci on ci.code = si.item_code
where s.status in ('active','trialing','past_due')
group by s.member_id, pl.monthly_rate_cents;
