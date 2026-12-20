# Ninja Nomad member database (v0.1 draft, Dec 20 2026)

- `schema.sql`: 21 tables, Postgres 15+ (Supabase-compatible), row-level security, encrypted ID numbers, audit log, rules (10 founder seats, home member cap, 45-day package hold).
- `seed.sql`: 8 fictional sample members. All names, addresses and numbers are made up.
- `sample-console.html`: staff console mock-up built from the seeded database.

Stack: Stripe = source of truth for money (mirrored via webhooks), Auth0 = logins (JWT `sub` matched to `members.auth0_sub`; staff have `role: staff` claim), Intercom = chat.

Run locally: `psql -d yourdb -f schema.sql -f seed.sql` (tables live in schema `nn`).

Open items: extra adult 50% and extra business $15 still provisional; notary partner; Anytime Mailbox has no confirmed data feed, so mail_items is entered by staff for now.
