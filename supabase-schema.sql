-- ============================================================
-- FRAME PERFECT — Supabase schema
-- Mirrors the feature set of the claude.ai prototype:
-- accounts, lists, levels, records (victor/verifier), points
-- (level-locked or rank-locked), legacy list, admin.
-- ============================================================

-- ---------- profiles (extends Supabase Auth) ----------
create table profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  username text unique not null,
  is_admin boolean not null default false,
  created_at timestamptz not null default now()
);

-- ---------- lists ----------
create table lists (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  owner_id uuid not null references profiles(id) on delete cascade,
  target_size int not null check (target_size > 0),
  rules text default '',
  points_mode text not null default 'level' check (points_mode in ('level','rank')),
  rank_points jsonb not null default '{}',  -- { "1": 100.00, "2": 90.00, ... }
  created_at timestamptz not null default now()
);

-- Optional: separate editors who can manage a list without being the owner.
-- Replaces the prototype's "list password" — a real app should use real
-- authorization instead of a second shared secret.
create table list_editors (
  list_id uuid references lists(id) on delete cascade,
  user_id uuid references profiles(id) on delete cascade,
  primary key (list_id, user_id)
);

-- ---------- levels (the main list) ----------
create table levels (
  id uuid primary key default gen_random_uuid(),
  list_id uuid not null references lists(id) on delete cascade,
  name text not null,
  difficulty text not null check (difficulty in
    ('easy','normal','hard','harder','insane',
     'demon-easy','demon-medium','demon-hard','demon-insane','demon-extreme')),
  verifier_id uuid references profiles(id),
  publisher text default '',
  points numeric(10,2) not null default 0,   -- used when points_mode = 'level'
  position int not null,
  image_url text,
  best_rank int not null,                     -- tracks all-time best position
  created_at timestamptz not null default now(),
  unique (list_id, position)
);

create table level_victors (
  level_id uuid references levels(id) on delete cascade,
  user_id uuid references profiles(id) on delete cascade,
  awarded_at timestamptz not null default now(),
  primary key (level_id, user_id)
);

-- ---------- legacy list (levels pushed off the main list) ----------
create table legacy_levels (
  id uuid primary key default gen_random_uuid(),  -- same id as the original level
  list_id uuid not null references lists(id) on delete cascade,
  name text not null,
  difficulty text,
  verifier_id uuid references profiles(id),
  publisher text default '',
  points numeric(10,2) not null default 0,   -- frozen at the moment it fell off
  best_rank int not null,
  pushed_off_by text,                        -- name of the level that displaced it
  fell_off_at timestamptz not null default now()
);

create table legacy_victors (
  legacy_level_id uuid references legacy_levels(id) on delete cascade,
  user_id uuid references profiles(id) on delete cascade,
  primary key (legacy_level_id, user_id)
);

-- ---------- records (victor / verifier submissions) ----------
create table records (
  id uuid primary key default gen_random_uuid(),
  list_id uuid not null references lists(id) on delete cascade,
  submitted_by uuid not null references profiles(id),
  type text not null check (type in ('victor','verifier')),
  level_id uuid references levels(id),        -- set for victor records
  level_name text,                            -- set for verifier records (level doesn't exist yet)
  difficulty text,                            -- set for verifier records
  video_url text,                             -- optional
  status text not null default 'pending' check (status in ('pending','accepted','declined')),
  decline_reason text,
  created_at timestamptz not null default now()
);

-- ============================================================
-- ROW LEVEL SECURITY
-- ============================================================
alter table profiles enable row level security;
alter table lists enable row level security;
alter table list_editors enable row level security;
alter table levels enable row level security;
alter table level_victors enable row level security;
alter table legacy_levels enable row level security;
alter table legacy_victors enable row level security;
alter table records enable row level security;

-- profiles: anyone signed in can look people up (verifier autocomplete, victor names);
-- only the owner can edit their own row.
create policy "profiles are readable by authenticated users"
  on profiles for select using (auth.role() = 'authenticated');
create policy "users manage their own profile"
  on profiles for update using (auth.uid() = id);

-- lists: readable by everyone (public list browsing); only the owner (or an
-- editor) can create/update/delete.
create policy "lists are publicly readable"
  on lists for select using (true);
create policy "owners create lists"
  on lists for insert with check (auth.uid() = owner_id);
create policy "owners and editors update lists"
  on lists for update using (
    auth.uid() = owner_id
    or exists (select 1 from list_editors e where e.list_id = id and e.user_id = auth.uid())
  );
create policy "owners delete lists"
  on lists for delete using (auth.uid() = owner_id);

-- levels: readable by everyone; writable by the list's owner/editors.
create policy "levels are publicly readable"
  on levels for select using (true);
create policy "owners and editors manage levels"
  on levels for all using (
    exists (
      select 1 from lists l
      where l.id = list_id
      and (l.owner_id = auth.uid()
           or exists (select 1 from list_editors e where e.list_id = l.id and e.user_id = auth.uid()))
    )
  );

-- level_victors: readable by everyone (drives the public victor COUNT);
-- only ever written by a server-side function (see accept_victor_record below),
-- never directly by a client, to keep the award flow trustworthy.
create policy "victors are publicly readable"
  on level_victors for select using (true);

-- legacy tables: read-only to everyone, written only by the trigger that
-- pushes a level off the main list (see below).
create policy "legacy levels are publicly readable"
  on legacy_levels for select using (true);
create policy "legacy victors are publicly readable"
  on legacy_victors for select using (true);

-- records: anyone signed in can submit (except onto their own list — enforce
-- in application code or a check constraint using a function); the submitter
-- can see their own records, and the list owner/editors can see and act on all.
create policy "submitters see their own records"
  on records for select using (auth.uid() = submitted_by);
create policy "owners and editors see all records for their list"
  on records for select using (
    exists (
      select 1 from lists l
      where l.id = list_id
      and (l.owner_id = auth.uid()
           or exists (select 1 from list_editors e where e.list_id = l.id and e.user_id = auth.uid()))
    )
  );
create policy "authenticated users submit records"
  on records for insert with check (auth.uid() = submitted_by);
create policy "owners and editors update record status"
  on records for update using (
    exists (
      select 1 from lists l
      where l.id = list_id
      and (l.owner_id = auth.uid()
           or exists (select 1 from list_editors e where e.list_id = l.id and e.user_id = auth.uid()))
    )
  );

-- ============================================================
-- SERVER-SIDE LOGIC (Postgres functions / triggers)
-- Ask Claude Code to implement these — don't let the client award
-- points or victor credit directly, or anyone could grant it to themselves.
-- ============================================================

-- accept_victor_record(record_id uuid)
--   - validates caller is the list owner/editor
--   - inserts into level_victors
--   - marks the record 'accepted'
--   - runs as SECURITY DEFINER so level_victors stays client-writeproof

-- accept_verifier_record(record_id uuid, level_data jsonb)
--   - validates caller is the list owner/editor
--   - inserts the new level (with verifier_id = record.submitted_by)
--   - marks the record 'accepted'

-- push_level_to_legacy(list_id uuid)
--   - trigger (or function called after insert on levels) that checks
--     count(levels) > target_size, and if so, moves the lowest-ranked
--     level (and its level_victors rows) into legacy_levels / legacy_victors

-- get_list_points(list_id uuid)
--   - a VIEW or function that derives each player's total points live:
--     sum of (level.points or rank_points[level.position]) for every level
--     where they're a victor or the verifier, across both levels and
--     legacy_levels. This is what keeps points auto-updating when a
--     level's point value or rank changes — don't store a cached total.

-- ============================================================
-- USERNAME-ONLY AUTH SUPPORT (added for the Next.js + Supabase rebuild)
-- Supabase Auth requires an email; the app derives a stable, non-routable
-- one from the username client-side (see src/lib/auth.ts) and never shows
-- it to the user. This trigger creates the matching `profiles` row the
-- moment `auth.users` gets a new row, using the username passed in
-- `options.data.username` at signUp — so profile creation can't be
-- skipped or forged by a client that talks to `profiles` directly.
-- ============================================================
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer set search_path = public
as $$
begin
  insert into public.profiles (id, username)
  values (new.id, new.raw_user_meta_data->>'username');
  return new;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- ============================================================
-- LEVEL BUILDER SUPPORT (added for the list-builder rebuild)
-- All four functions run as SECURITY INVOKER (the caller's own privileges),
-- so the existing "owners and editors manage levels" RLS policy is what
-- actually authorizes these calls — a non-owner calling them just hits a
-- row-level-security error, same as a raw INSERT/UPDATE/DELETE would.
--
-- The "+100000, then -100000 (+/-1)" two-step updates below are a standard
-- way to bulk-shift a column with a UNIQUE constraint (list_id, position)
-- without transient collisions: Postgres checks uniqueness per row as a
-- statement executes, so shifting several rows into each other's old slots
-- in one UPDATE can fail depending on row processing order. Moving them
-- out of the whole occupied range first, then back in, sidesteps that.
-- ============================================================

-- A list's moderator can never be credited as a level's verifier — that
-- requires a separate account. Enforced here (not just in the client) so
-- it holds regardless of how a row gets written.
create or replace function public.check_verifier_not_owner()
returns trigger
language plpgsql
as $$
declare
  v_owner uuid;
begin
  if new.verifier_id is not null then
    select owner_id into v_owner from lists where id = new.list_id;
    if v_owner = new.verifier_id then
      raise exception 'The list moderator cannot be the verifier of their own level.';
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists levels_verifier_not_owner on levels;
create trigger levels_verifier_not_owner
  before insert or update on levels
  for each row execute function public.check_verifier_not_owner();

-- add_level: inserts a level at a (clamped) position, shifting everything
-- at/after it down by one. If that pushes the list past its target size,
-- the now-lowest-ranked level is archived into legacy_levels/legacy_victors.
create or replace function public.add_level(
  p_list_id uuid,
  p_position int,
  p_name text,
  p_difficulty text,
  p_verifier_id uuid,
  p_publisher text,
  p_points numeric,
  p_image_url text
) returns levels
language plpgsql
security invoker
as $$
declare
  v_count int;
  v_target_size int;
  v_clamped_pos int;
  v_new_level levels;
  v_pushed_id uuid;
begin
  select count(*) into v_count from levels where list_id = p_list_id;
  select target_size into v_target_size from lists where id = p_list_id;
  if v_target_size is null then
    raise exception 'list not found';
  end if;

  v_clamped_pos := greatest(1, least(coalesce(p_position, v_count + 1), v_count + 1));

  update levels set position = position + 100000
    where list_id = p_list_id and position >= v_clamped_pos;
  update levels set position = position - 100000 + 1
    where list_id = p_list_id and position >= 100000;

  insert into levels (list_id, name, difficulty, verifier_id, publisher, points, position, image_url, best_rank)
  values (p_list_id, p_name, p_difficulty, p_verifier_id, p_publisher, p_points, v_clamped_pos, p_image_url, v_clamped_pos)
  returning * into v_new_level;

  select count(*) into v_count from levels where list_id = p_list_id;
  if v_count > v_target_size then
    select id into v_pushed_id from levels where list_id = p_list_id order by position desc limit 1;

    insert into legacy_levels (id, list_id, name, difficulty, verifier_id, publisher, points, best_rank, pushed_off_by)
    select id, list_id, name, difficulty, verifier_id, publisher, points, best_rank, p_name
    from levels where id = v_pushed_id;

    insert into legacy_victors (legacy_level_id, user_id)
    select level_id, user_id from level_victors where level_id = v_pushed_id;

    delete from levels where id = v_pushed_id;
  end if;

  return v_new_level;
end;
$$;

-- update_level: edits a level's fields and, if its position changed,
-- shifts only the levels between its old and new slot.
--
-- Bug fixed here: the shift used to run before the edited row moved out
-- of its own old slot, so a level being shifted into that slot collided
-- with the edited row still sitting there — e.g. moving C from #3 to #1
-- in [A#1,B#2,C#3] shifts B from #2 to #3, but C hasn't left #3 yet, so
-- two rows both claim #3 and the UNIQUE(list_id, position) constraint
-- rejects the whole update. Parking the edited row at position -1 first
-- (outside any valid range) guarantees the shift can never land on it.
create or replace function public.update_level(
  p_level_id uuid,
  p_position int,
  p_name text,
  p_difficulty text,
  p_verifier_id uuid,
  p_publisher text,
  p_points numeric,
  p_image_url text
) returns levels
language plpgsql
security invoker
as $$
declare
  v_list_id uuid;
  v_old_pos int;
  v_count int;
  v_clamped_pos int;
  v_updated levels;
begin
  select list_id, position into v_list_id, v_old_pos from levels where id = p_level_id;
  if v_list_id is null then
    raise exception 'level not found';
  end if;

  select count(*) into v_count from levels where list_id = v_list_id and id <> p_level_id;
  v_clamped_pos := greatest(1, least(coalesce(p_position, v_old_pos), v_count + 1));

  if v_clamped_pos <> v_old_pos then
    update levels set position = -1 where id = p_level_id;

    if v_clamped_pos < v_old_pos then
      update levels set position = position + 100000
        where list_id = v_list_id and position >= v_clamped_pos and position < v_old_pos;
      update levels set position = position - 100000 + 1
        where list_id = v_list_id and position >= 100000;
    else
      update levels set position = position + 100000
        where list_id = v_list_id and position > v_old_pos and position <= v_clamped_pos;
      update levels set position = position - 100000 - 1
        where list_id = v_list_id and position >= 100000;
    end if;
  end if;

  update levels
    set name = p_name,
        difficulty = p_difficulty,
        verifier_id = p_verifier_id,
        publisher = p_publisher,
        points = p_points,
        position = v_clamped_pos,
        image_url = p_image_url,
        best_rank = least(best_rank, v_clamped_pos)
    where id = p_level_id
    returning * into v_updated;

  return v_updated;
end;
$$;

-- delete_level: removes a level and closes the position gap it leaves.
-- A manual delete never archives to the legacy list — only add_level's
-- target-size overflow does that.
create or replace function public.delete_level(p_level_id uuid)
returns void
language plpgsql
security invoker
as $$
declare
  v_list_id uuid;
  v_position int;
begin
  select list_id, position into v_list_id, v_position from levels where id = p_level_id;
  if v_list_id is null then
    return;
  end if;

  delete from levels where id = p_level_id;

  update levels set position = position + 100000
    where list_id = v_list_id and position > v_position;
  update levels set position = position - 100000 - 1
    where list_id = v_list_id and position >= 100000;
end;
$$;

-- reorder_levels: applied after a drag-and-drop reorder on the client —
-- takes the full new ordering as an array of level ids and reassigns
-- positions 1..N to match, updating best_rank for any level whose
-- position just improved.
create or replace function public.reorder_levels(p_list_id uuid, p_ordered_ids uuid[])
returns void
language plpgsql
security invoker
as $$
declare
  v_id uuid;
  v_pos int;
begin
  if (select count(*) from levels where list_id = p_list_id) <> coalesce(array_length(p_ordered_ids, 1), 0) then
    raise exception 'ordered_ids does not match the list''s level count';
  end if;

  update levels set position = position + 100000 where list_id = p_list_id;

  v_pos := 1;
  foreach v_id in array p_ordered_ids loop
    update levels
      set position = v_pos,
          best_rank = least(best_rank, v_pos)
      where id = v_id and list_id = p_list_id;
    v_pos := v_pos + 1;
  end loop;
end;
$$;

-- ============================================================
-- RECORDS + EDITORS SUPPORT (added for the records/points/settings rebuild)
-- ============================================================

-- list_editors had RLS enabled from the start but was never given any
-- policies, which under RLS's default-deny means nobody — not even the
-- list owner — could read or write it. This was a gap in the original
-- schema; the "invite an editor" feature in Settings needs these.
create policy "list editors are readable by authenticated users"
  on list_editors for select using (auth.role() = 'authenticated');
create policy "list owners manage editors"
  on list_editors for all using (
    exists (select 1 from lists l where l.id = list_id and l.owner_id = auth.uid())
  ) with check (
    exists (select 1 from lists l where l.id = list_id and l.owner_id = auth.uid())
  );

-- A list's own owner can't submit a record to it (there'd be no one left
-- to moderate the review). The submit-record page already hides itself
-- from owners, but this holds regardless of how a row gets written.
create or replace function public.check_record_not_from_owner()
returns trigger
language plpgsql
as $$
declare
  v_owner uuid;
begin
  select owner_id into v_owner from lists where id = new.list_id;
  if v_owner = new.submitted_by then
    raise exception 'The list owner cannot submit a record to their own list.';
  end if;
  return new;
end;
$$;

drop trigger if exists records_not_from_owner on records;
create trigger records_not_from_owner
  before insert on records
  for each row execute function public.check_record_not_from_owner();

-- accept_victor_record: the only path allowed to write level_victors (see
-- the "victors are publicly readable" policy's comment above — there is no
-- client insert policy on that table). Runs as SECURITY DEFINER, so it
-- re-checks ownership itself rather than relying on RLS.
create or replace function public.accept_victor_record(p_record_id uuid)
returns void
language plpgsql
security definer set search_path = public
as $$
declare
  v_list_id uuid;
  v_level_id uuid;
  v_submitted_by uuid;
  v_status text;
  v_owner uuid;
  v_is_editor boolean;
begin
  select list_id, level_id, submitted_by, status
    into v_list_id, v_level_id, v_submitted_by, v_status
  from records where id = p_record_id and type = 'victor';

  if v_list_id is null then
    raise exception 'record not found';
  end if;
  if v_status <> 'pending' then
    raise exception 'record is not pending';
  end if;

  select owner_id into v_owner from lists where id = v_list_id;
  select exists(select 1 from list_editors where list_id = v_list_id and user_id = auth.uid())
    into v_is_editor;
  if auth.uid() is distinct from v_owner and not v_is_editor then
    raise exception 'not authorized';
  end if;

  insert into level_victors (level_id, user_id)
  values (v_level_id, v_submitted_by)
  on conflict do nothing;

  update records set status = 'accepted' where id = p_record_id;
end;
$$;

-- ============================================================
-- ADMIN SUPPORT (added for the admin console rebuild)
-- ============================================================

-- Testing-sandbox accounts get this flag; their lists are hidden from
-- everyone but themselves and admins (see the updated "lists are publicly
-- readable" policy below) — real isolation enforced in RLS, not just a
-- different UI path.
alter table profiles add column if not exists is_test boolean not null default false;

-- The existing "users manage their own profile" policy lets a user UPDATE
-- their own row with no column restriction — meaning, as originally
-- written, anyone could set their own is_admin to true from the browser.
-- This trigger closes that: is_admin/is_test can only change when the
-- request has no end-user JWT attached, i.e. a raw SQL Editor query or a
-- server action using the service_role key — never the normal logged-in
-- client. This is also how the very first admin account gets promoted:
-- manually, once, via the SQL Editor.
create or replace function public.protect_privilege_flags()
returns trigger
language plpgsql
as $$
begin
  if (new.is_admin is distinct from old.is_admin or new.is_test is distinct from old.is_test)
     and auth.uid() is not null then
    raise exception 'is_admin and is_test can only be changed outside the normal client (SQL editor or a service-role server action).';
  end if;
  return new;
end;
$$;

drop trigger if exists profiles_protect_privilege_flags on profiles;
create trigger profiles_protect_privilege_flags
  before update on profiles
  for each row execute function public.protect_privilege_flags();

-- Admins can rename any account (used for the Testing sandbox's "rename a
-- tester" feature); protect_privilege_flags above still blocks is_admin/
-- is_test changes even through this policy, so this can't be used to
-- self-promote.
create policy "admins manage any profile"
  on profiles for update using (
    exists (select 1 from profiles p where p.id = auth.uid() and p.is_admin)
  );

-- Update handle_new_user so a tester account created with
-- options.data.is_test = true (set server-side, using the service role —
-- see is_test's protection above) gets is_test set at creation time. This
-- is an INSERT, not an UPDATE, so protect_privilege_flags doesn't apply to
-- it — the trigger only guards changes to an existing row.
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer set search_path = public
as $$
begin
  insert into public.profiles (id, username, is_test)
  values (
    new.id,
    new.raw_user_meta_data->>'username',
    coalesce((new.raw_user_meta_data->>'is_test')::boolean, false)
  );
  return new;
end;
$$;

-- Replaces the original "lists are publicly readable" policy: same public
-- readability, except a list owned by a testing-sandbox account is hidden
-- from everyone except that tester and admins — keeping sandbox data out
-- of real users' dashboards, search, and stats.
drop policy if exists "lists are publicly readable" on lists;
create policy "lists are publicly readable"
  on lists for select using (
    not exists (select 1 from profiles p where p.id = owner_id and p.is_test)
    or auth.uid() = owner_id
    or exists (select 1 from profiles p where p.id = auth.uid() and p.is_admin)
  );

-- Hiding a tester's own lists (above) isn't enough on its own — a tester
-- browsing a REAL list still passes every other check as an ordinary
-- non-owner user, so without this they could submit a real record onto
-- someone else's real list (or vice versa) just by using the app
-- normally, no dev tools required. This keeps records — and therefore
-- points and victor credit — from crossing the sandbox boundary either
-- direction: a submitter and the list they're submitting to must both be
-- test, or both be real.
create or replace function public.check_record_not_from_owner()
returns trigger
language plpgsql
as $$
declare
  v_owner uuid;
  v_submitter_is_test boolean;
  v_owner_is_test boolean;
begin
  select owner_id into v_owner from lists where id = new.list_id;
  if v_owner = new.submitted_by then
    raise exception 'The list owner cannot submit a record to their own list.';
  end if;

  select is_test into v_submitter_is_test from profiles where id = new.submitted_by;
  select is_test into v_owner_is_test from profiles where id = v_owner;
  if coalesce(v_submitter_is_test, false) is distinct from coalesce(v_owner_is_test, false) then
    raise exception 'Testing sandbox accounts can only submit records to testing sandbox lists.';
  end if;

  return new;
end;
$$;

-- ============================================================
-- FIX: RLS RECURSION BETWEEN lists AND list_editors
-- "owners and editors update lists" (on lists) checks list_editors; "list
-- owners manage editors" (on list_editors, added for the Settings
-- editor-invite feature) checks lists right back. That's a genuine cycle
-- — Postgres refuses to evaluate a policy that requires re-evaluating
-- itself before finishing, and errors with "infinite recursion detected
-- in policy for relation lists" the moment anything hits an UPDATE on
-- lists (Points Config's and Settings' Save buttons both do).
--
-- Fix: do the ownership/editor check in a SECURITY DEFINER function
-- instead of inline in each policy. Its internal queries run as the
-- function's owner (which owns these tables), so they bypass RLS instead
-- of re-triggering the very policies calling it — breaking the cycle.
-- ============================================================
create or replace function public.is_list_owner_or_editor(p_list_id uuid, p_user_id uuid)
returns boolean
language sql
security definer
set search_path = public
stable
as $$
  select exists (select 1 from lists l where l.id = p_list_id and l.owner_id = p_user_id)
      or exists (select 1 from list_editors e where e.list_id = p_list_id and e.user_id = p_user_id);
$$;

drop policy if exists "owners and editors update lists" on lists;
create policy "owners and editors update lists"
  on lists for update using (public.is_list_owner_or_editor(id, auth.uid()));

drop policy if exists "owners and editors manage levels" on levels;
create policy "owners and editors manage levels"
  on levels for all using (public.is_list_owner_or_editor(list_id, auth.uid()));

drop policy if exists "owners and editors see all records for their list" on records;
create policy "owners and editors see all records for their list"
  on records for select using (public.is_list_owner_or_editor(list_id, auth.uid()));

drop policy if exists "owners and editors update record status" on records;
create policy "owners and editors update record status"
  on records for update using (public.is_list_owner_or_editor(list_id, auth.uid()));

-- ============================================================
-- FIX: A LEVEL'S VERIFIER SHOULDN'T ALSO SUBMIT A VICTOR RECORD FOR IT
-- Enforced here (not just hidden in the submit form) so it holds
-- regardless of how a row gets written.
-- ============================================================
create or replace function public.check_record_not_from_owner()
returns trigger
language plpgsql
as $$
declare
  v_owner uuid;
  v_submitter_is_test boolean;
  v_owner_is_test boolean;
  v_level_verifier uuid;
begin
  select owner_id into v_owner from lists where id = new.list_id;
  if v_owner = new.submitted_by then
    raise exception 'The list owner cannot submit a record to their own list.';
  end if;

  select is_test into v_submitter_is_test from profiles where id = new.submitted_by;
  select is_test into v_owner_is_test from profiles where id = v_owner;
  if coalesce(v_submitter_is_test, false) is distinct from coalesce(v_owner_is_test, false) then
    raise exception 'Testing sandbox accounts can only submit records to testing sandbox lists.';
  end if;

  if new.type = 'victor' and new.level_id is not null then
    select verifier_id into v_level_verifier from levels where id = new.level_id;
    if v_level_verifier is not null and v_level_verifier = new.submitted_by then
      raise exception 'The verifier of a level cannot also submit a victor record for it — they already get credit for it as its verifier.';
    end if;
  end if;

  return new;
end;
$$;

-- ============================================================
-- LEVEL COMPLETIONS DROPDOWN + VIDEO PRIVACY
-- Clicking a level's victor count now shows who verified and beat it
-- (in order), each with a play button if they left a video public. The
-- video's real URL is never exposed for a submitter who marked it
-- private — get_level_completions (below) is the *only* path that can
-- surface a video_url outside the moderator's own Record Feed, and it
-- nulls out private ones itself, so there's no client-side "hide the
-- button" step to bypass.
-- ============================================================

alter table records add column if not exists video_private boolean not null default false;

-- Links a victor-credit row back to the record that earned it, and a
-- level's verifier back to the record that verified it (when there is
-- one — a verifier set directly through Add/Edit Level has no record).
alter table level_victors add column if not exists record_id uuid references records(id) on delete set null;
alter table legacy_victors add column if not exists record_id uuid references records(id) on delete set null;
alter table levels add column if not exists verifier_record_id uuid references records(id) on delete set null;
alter table legacy_levels add column if not exists verifier_record_id uuid references records(id) on delete set null;

-- accept_victor_record now also stamps which record earned the credit.
create or replace function public.accept_victor_record(p_record_id uuid)
returns void
language plpgsql
security definer set search_path = public
as $$
declare
  v_list_id uuid;
  v_level_id uuid;
  v_submitted_by uuid;
  v_status text;
  v_owner uuid;
  v_is_editor boolean;
begin
  select list_id, level_id, submitted_by, status
    into v_list_id, v_level_id, v_submitted_by, v_status
  from records where id = p_record_id and type = 'victor';

  if v_list_id is null then
    raise exception 'record not found';
  end if;
  if v_status <> 'pending' then
    raise exception 'record is not pending';
  end if;

  select owner_id into v_owner from lists where id = v_list_id;
  select exists(select 1 from list_editors where list_id = v_list_id and user_id = auth.uid())
    into v_is_editor;
  if auth.uid() is distinct from v_owner and not v_is_editor then
    raise exception 'not authorized';
  end if;

  insert into level_victors (level_id, user_id, record_id)
  values (v_level_id, v_submitted_by, p_record_id)
  on conflict (level_id, user_id) do update set record_id = excluded.record_id;

  update records set status = 'accepted' where id = p_record_id;
end;
$$;

-- add_level's legacy-archive step now carries verifier_record_id (on the
-- level) and each victor's record_id along when a level falls off.
create or replace function public.add_level(
  p_list_id uuid,
  p_position int,
  p_name text,
  p_difficulty text,
  p_verifier_id uuid,
  p_publisher text,
  p_points numeric,
  p_image_url text
) returns levels
language plpgsql
security invoker
as $$
declare
  v_count int;
  v_target_size int;
  v_clamped_pos int;
  v_new_level levels;
  v_pushed_id uuid;
begin
  select count(*) into v_count from levels where list_id = p_list_id;
  select target_size into v_target_size from lists where id = p_list_id;
  if v_target_size is null then
    raise exception 'list not found';
  end if;

  v_clamped_pos := greatest(1, least(coalesce(p_position, v_count + 1), v_count + 1));

  update levels set position = position + 100000
    where list_id = p_list_id and position >= v_clamped_pos;
  update levels set position = position - 100000 + 1
    where list_id = p_list_id and position >= 100000;

  insert into levels (list_id, name, difficulty, verifier_id, publisher, points, position, image_url, best_rank)
  values (p_list_id, p_name, p_difficulty, p_verifier_id, p_publisher, p_points, v_clamped_pos, p_image_url, v_clamped_pos)
  returning * into v_new_level;

  select count(*) into v_count from levels where list_id = p_list_id;
  if v_count > v_target_size then
    select id into v_pushed_id from levels where list_id = p_list_id order by position desc limit 1;

    insert into legacy_levels (id, list_id, name, difficulty, verifier_id, publisher, points, best_rank, pushed_off_by, verifier_record_id)
    select id, list_id, name, difficulty, verifier_id, publisher, points, best_rank, p_name, verifier_record_id
    from levels where id = v_pushed_id;

    insert into legacy_victors (legacy_level_id, user_id, record_id)
    select level_id, user_id, record_id from level_victors where level_id = v_pushed_id;

    delete from levels where id = v_pushed_id;
  end if;

  return v_new_level;
end;
$$;

-- update_level now clears verifier_record_id whenever the verifier
-- actually changes, so a stale record never gets attributed to whoever's
-- newly set as verifier. `verifier_id` on the right-hand side below
-- refers to the row's value *before* this UPDATE, per standard SQL.
create or replace function public.update_level(
  p_level_id uuid,
  p_position int,
  p_name text,
  p_difficulty text,
  p_verifier_id uuid,
  p_publisher text,
  p_points numeric,
  p_image_url text
) returns levels
language plpgsql
security invoker
as $$
declare
  v_list_id uuid;
  v_old_pos int;
  v_count int;
  v_clamped_pos int;
  v_updated levels;
begin
  select list_id, position into v_list_id, v_old_pos from levels where id = p_level_id;
  if v_list_id is null then
    raise exception 'level not found';
  end if;

  select count(*) into v_count from levels where list_id = v_list_id and id <> p_level_id;
  v_clamped_pos := greatest(1, least(coalesce(p_position, v_old_pos), v_count + 1));

  if v_clamped_pos <> v_old_pos then
    update levels set position = -1 where id = p_level_id;

    if v_clamped_pos < v_old_pos then
      update levels set position = position + 100000
        where list_id = v_list_id and position >= v_clamped_pos and position < v_old_pos;
      update levels set position = position - 100000 + 1
        where list_id = v_list_id and position >= 100000;
    else
      update levels set position = position + 100000
        where list_id = v_list_id and position > v_old_pos and position <= v_clamped_pos;
      update levels set position = position - 100000 - 1
        where list_id = v_list_id and position >= 100000;
    end if;
  end if;

  update levels
    set name = p_name,
        difficulty = p_difficulty,
        verifier_id = p_verifier_id,
        publisher = p_publisher,
        points = p_points,
        position = v_clamped_pos,
        image_url = p_image_url,
        best_rank = least(best_rank, v_clamped_pos),
        verifier_record_id = case when verifier_id is distinct from p_verifier_id then null else verifier_record_id end
    where id = p_level_id
    returning * into v_updated;

  return v_updated;
end;
$$;

-- get_level_completions: verifier first, then victors in the order they
-- were accepted ("1st victor", "2nd victor", ...), each with a video_url
-- that's already null'd out if the submitter marked it private.
create or replace function public.get_level_completions(p_level_id uuid)
returns table(role text, user_id uuid, username text, video_url text)
language sql
security definer
set search_path = public
stable
as $$
  select role, user_id, username, video_url from (
    select 'verifier'::text as role, p.id as user_id, p.username,
      case when r.video_private then null else r.video_url end as video_url,
      0 as sort_order, l.created_at as sort_time
    from levels l
    join profiles p on p.id = l.verifier_id
    left join records r on r.id = l.verifier_record_id
    where l.id = p_level_id and l.verifier_id is not null

    union all

    select 'victor'::text as role, p.id as user_id, p.username,
      case when r.video_private then null else r.video_url end as video_url,
      1 as sort_order, lv.awarded_at as sort_time
    from level_victors lv
    join profiles p on p.id = lv.user_id
    left join records r on r.id = lv.record_id
    where lv.level_id = p_level_id
  ) combined
  order by sort_order, sort_time asc;
$$;

-- ============================================================
-- LEVEL DESCRIPTIONS
-- Editors write/edit a level's description from the Add/Edit Level modal;
-- anyone (viewer or editor) reads it from a dropdown on the level card,
-- opened by clicking the level's name.
-- ============================================================

alter table levels add column if not exists description text not null default '';

-- add_level/update_level gain a p_description param — a genuine signature
-- change, so the old 8-arg overloads must be dropped explicitly, or
-- `create or replace` would leave them alongside the new 9-arg versions
-- instead of replacing them.
drop function if exists public.add_level(uuid, int, text, text, uuid, text, numeric, text);
drop function if exists public.update_level(uuid, int, text, text, uuid, text, numeric, text);

create or replace function public.add_level(
  p_list_id uuid,
  p_position int,
  p_name text,
  p_difficulty text,
  p_verifier_id uuid,
  p_publisher text,
  p_points numeric,
  p_image_url text,
  p_description text default ''
) returns levels
language plpgsql
security invoker
as $$
declare
  v_count int;
  v_target_size int;
  v_clamped_pos int;
  v_new_level levels;
  v_pushed_id uuid;
begin
  select count(*) into v_count from levels where list_id = p_list_id;
  select target_size into v_target_size from lists where id = p_list_id;
  if v_target_size is null then
    raise exception 'list not found';
  end if;

  v_clamped_pos := greatest(1, least(coalesce(p_position, v_count + 1), v_count + 1));

  update levels set position = position + 100000
    where list_id = p_list_id and position >= v_clamped_pos;
  update levels set position = position - 100000 + 1
    where list_id = p_list_id and position >= 100000;

  insert into levels (list_id, name, difficulty, verifier_id, publisher, points, position, image_url, best_rank, description)
  values (p_list_id, p_name, p_difficulty, p_verifier_id, p_publisher, p_points, v_clamped_pos, p_image_url, v_clamped_pos, coalesce(p_description, ''))
  returning * into v_new_level;

  select count(*) into v_count from levels where list_id = p_list_id;
  if v_count > v_target_size then
    select id into v_pushed_id from levels where list_id = p_list_id order by position desc limit 1;

    insert into legacy_levels (id, list_id, name, difficulty, verifier_id, publisher, points, best_rank, pushed_off_by, verifier_record_id)
    select id, list_id, name, difficulty, verifier_id, publisher, points, best_rank, p_name, verifier_record_id
    from levels where id = v_pushed_id;

    insert into legacy_victors (legacy_level_id, user_id, record_id)
    select level_id, user_id, record_id from level_victors where level_id = v_pushed_id;

    delete from levels where id = v_pushed_id;
  end if;

  return v_new_level;
end;
$$;

create or replace function public.update_level(
  p_level_id uuid,
  p_position int,
  p_name text,
  p_difficulty text,
  p_verifier_id uuid,
  p_publisher text,
  p_points numeric,
  p_image_url text,
  p_description text default ''
) returns levels
language plpgsql
security invoker
as $$
declare
  v_list_id uuid;
  v_old_pos int;
  v_count int;
  v_clamped_pos int;
  v_updated levels;
begin
  select list_id, position into v_list_id, v_old_pos from levels where id = p_level_id;
  if v_list_id is null then
    raise exception 'level not found';
  end if;

  select count(*) into v_count from levels where list_id = v_list_id and id <> p_level_id;
  v_clamped_pos := greatest(1, least(coalesce(p_position, v_old_pos), v_count + 1));

  if v_clamped_pos <> v_old_pos then
    update levels set position = -1 where id = p_level_id;

    if v_clamped_pos < v_old_pos then
      update levels set position = position + 100000
        where list_id = v_list_id and position >= v_clamped_pos and position < v_old_pos;
      update levels set position = position - 100000 + 1
        where list_id = v_list_id and position >= 100000;
    else
      update levels set position = position + 100000
        where list_id = v_list_id and position > v_old_pos and position <= v_clamped_pos;
      update levels set position = position - 100000 - 1
        where list_id = v_list_id and position >= 100000;
    end if;
  end if;

  update levels
    set name = p_name,
        difficulty = p_difficulty,
        verifier_id = p_verifier_id,
        publisher = p_publisher,
        points = p_points,
        position = v_clamped_pos,
        image_url = p_image_url,
        description = coalesce(p_description, ''),
        best_rank = least(best_rank, v_clamped_pos),
        verifier_record_id = case when verifier_id is distinct from p_verifier_id then null else verifier_record_id end
    where id = p_level_id
    returning * into v_updated;

  return v_updated;
end;
$$;

-- ============================================================
-- PROGRESS TAB
-- Freeform "what I'm working on" board, one section per list. A player
-- posts a block for a level they're beating (an existing list level —
-- the header shows its live position, e.g. "Ship of Fools (Top 5)") or
-- verifying (a level not on the list yet, so they supply its name, an
-- estimated rank, the publisher, and a thumbnail — header reads "Ship of
-- Fools (Verifying Top 5)"). Up to three "runs" record the percentage
-- stretch of the level reached on a given attempt (e.g. 12%-84%), shown
-- as a progress bar; editable any time by the author. Display order is
-- manual (position), drag-and-drop reorderable by the list's owner/
-- editors only, via the reorder_progress_blocks() function (checks
-- authorization itself, not RLS). Public read, same as everything else
-- in a list; writes are author-only except delete (also owner/editors).
-- ============================================================

create table level_progress (
  id uuid primary key default gen_random_uuid(),
  list_id uuid not null references lists(id) on delete cascade,
  user_id uuid not null references profiles(id) on delete cascade,
  mode text not null check (mode in ('beating', 'verifying')),
  level_id uuid references levels(id) on delete cascade,      -- set when mode = 'beating'
  level_name text,                                            -- set when mode = 'verifying'
  estimated_rank int,                                         -- set when mode = 'verifying'
  publisher text not null default '',                         -- verifying: the level's publisher
  thumbnail_url text,                                         -- verifying: optional, same data-URI pattern as levels.image_url
  runs jsonb not null default '[]',                           -- up to 3 { "start": int, "end": int } percentage ranges
  position int not null default 0,                            -- manual display order within the list, owner/editor-reorderable
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (
    (mode = 'beating' and level_id is not null and level_name is null and estimated_rank is null)
    or
    (mode = 'verifying' and level_id is null and level_name is not null and estimated_rank is not null and estimated_rank > 0)
  )
);

alter table level_progress enable row level security;

create policy "progress blocks are publicly readable"
  on level_progress for select using (true);

create policy "players add their own progress blocks"
  on level_progress for insert with check (auth.uid() = user_id);

create policy "players edit their own progress blocks"
  on level_progress for update using (auth.uid() = user_id);

create policy "authors and list managers delete progress blocks"
  on level_progress for delete using (
    auth.uid() = user_id
    or exists (
      select 1 from lists l
      where l.id = list_id
      and (l.owner_id = auth.uid()
           or exists (select 1 from list_editors e where e.list_id = l.id and e.user_id = auth.uid()))
    )
  );

-- reorder_progress_blocks: applied after a drag-and-drop reorder on the
-- client — takes the full new ordering as an array of block ids and
-- reassigns positions 1..N to match. Owner/editors only — checked
-- explicitly (security definer, so it isn't just relying on the
-- author-only update policy above, which would otherwise let a regular
-- player quietly reposition their own single block via this RPC).
create or replace function public.reorder_progress_blocks(p_list_id uuid, p_ordered_ids uuid[])
returns void
language plpgsql
security definer set search_path = public
as $$
declare
  v_id uuid;
  v_pos int;
begin
  if not public.is_list_owner_or_editor(p_list_id, auth.uid()) then
    raise exception 'not authorized';
  end if;

  if (select count(*) from level_progress where list_id = p_list_id) <> coalesce(array_length(p_ordered_ids, 1), 0) then
    raise exception 'ordered_ids does not match the list''s progress block count';
  end if;

  update level_progress set position = position + 100000 where list_id = p_list_id;

  v_pos := 1;
  foreach v_id in array p_ordered_ids loop
    update level_progress
      set position = v_pos
      where id = v_id and list_id = p_list_id;
    v_pos := v_pos + 1;
  end loop;
end;
$$;

-- ============================================================
-- LET OWNERS AND EDITORS SUBMIT AND ACCEPT THEIR OWN RECORDS
-- A list's moderators can now submit records to their own list and
-- accept them from the Record Feed, so:
--   - check_record_not_from_owner no longer rejects the owner (the
--     sandbox and verifier-can't-also-be-a-victor checks stay), and
--   - the owner may be credited as a level's verifier (needed when they
--     accept their own verifier record).
-- ============================================================
create or replace function public.check_record_not_from_owner()
returns trigger
language plpgsql
as $$
declare
  v_owner uuid;
  v_submitter_is_test boolean;
  v_owner_is_test boolean;
  v_level_verifier uuid;
begin
  select owner_id into v_owner from lists where id = new.list_id;

  select is_test into v_submitter_is_test from profiles where id = new.submitted_by;
  select is_test into v_owner_is_test from profiles where id = v_owner;
  if coalesce(v_submitter_is_test, false) is distinct from coalesce(v_owner_is_test, false) then
    raise exception 'Testing sandbox accounts can only submit records to testing sandbox lists.';
  end if;

  if new.type = 'victor' and new.level_id is not null then
    select verifier_id into v_level_verifier from levels where id = new.level_id;
    if v_level_verifier is not null and v_level_verifier = new.submitted_by then
      raise exception 'The verifier of a level cannot also submit a victor record for it — they already get credit for it as its verifier.';
    end if;
  end if;

  return new;
end;
$$;

drop trigger if exists levels_verifier_not_owner on levels;
drop function if exists public.check_verifier_not_owner();

-- ============================================================
-- LEVEL PLACEMENT HISTORY + TIME MACHINE
-- Every committed change to a list (levels, victors, legacy, points
-- config) records one snapshot of the list's full state. Snapshots are
-- taken by DEFERRED constraint triggers, so they fire once at commit and
-- see the final state of each RPC (never the transient +100000 position
-- shuffles), and no write path can skip them. The cause of each change
-- (a level added / moved / removed) is inferred by diffing against the
-- previous snapshot, which is what lets a level's history say *why* it
-- moved ("pushed down when X was added at #2").
--
-- Images and descriptions aren't snapshotted (they're large, and not
-- part of placement or points); the time machine shows a level's current
-- ones.
-- ============================================================

create table if not exists list_snapshots (
  id bigserial primary key,
  list_id uuid not null references lists(id) on delete cascade,
  created_at timestamptz not null default now(),
  actor_id uuid references profiles(id) on delete set null,
  cause jsonb not null default '{}',
  state jsonb not null
);
create index if not exists list_snapshots_list_time on list_snapshots (list_id, created_at, id);

alter table list_snapshots enable row level security;
drop policy if exists "list snapshots follow list visibility" on list_snapshots;
create policy "list snapshots follow list visibility"
  on list_snapshots for select using (exists (select 1 from lists l where l.id = list_id));
-- No insert/update/delete policies: only the security-definer snapshot
-- function below writes here.

create or replace function public.build_list_state(p_list_id uuid)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select jsonb_build_object(
    'points_mode', l.points_mode,
    'rank_points', l.rank_points,
    'target_size', l.target_size,
    'levels', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', lv.id, 'name', lv.name, 'difficulty', lv.difficulty, 'position', lv.position,
        'points', lv.points, 'verifier_id', lv.verifier_id, 'publisher', lv.publisher,
        'victors', coalesce((select jsonb_agg(v.user_id order by v.awarded_at, v.user_id)
                             from level_victors v where v.level_id = lv.id), '[]'::jsonb)
      ) order by lv.position)
      from levels lv where lv.list_id = l.id
    ), '[]'::jsonb),
    'legacy', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', g.id, 'name', g.name, 'difficulty', g.difficulty, 'points', g.points,
        'best_rank', g.best_rank, 'pushed_off_by', g.pushed_off_by, 'verifier_id', g.verifier_id,
        'victors', coalesce((select jsonb_agg(v.user_id order by v.user_id)
                             from legacy_victors v where v.legacy_level_id = g.id), '[]'::jsonb)
      ) order by g.best_rank, g.id)
      from legacy_levels g where g.list_id = l.id
    ), '[]'::jsonb)
  )
  from lists l where l.id = p_list_id;
$$;

create or replace function public.snapshot_list(p_list_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_new jsonb;
  v_prev jsonb;
  v_cause jsonb;
  v_row record;
begin
  if not exists (select 1 from lists where id = p_list_id) then
    return; -- the list itself is being deleted
  end if;

  v_new := public.build_list_state(p_list_id);
  select state into v_prev from list_snapshots
    where list_id = p_list_id order by created_at desc, id desc limit 1;

  if v_prev is not null and v_prev = v_new then
    return; -- nothing that matters changed (e.g. rules text, verifier_record_id)
  end if;

  if v_prev is null then
    v_cause := jsonb_build_object('type', 'created');
  else
    -- A level that wasn't on the main list before: an addition.
    select n.e into v_row from jsonb_array_elements(v_new->'levels') as n(e)
      where not exists (select 1 from jsonb_array_elements(v_prev->'levels') as p(e) where p.e->>'id' = n.e->>'id')
      order by (n.e->>'position')::int limit 1;
    if found then
      v_cause := jsonb_build_object('type', 'add', 'level_id', v_row.e->>'id', 'level_name', v_row.e->>'name',
                                    'to', (v_row.e->>'position')::int);
    else
      -- A level that left the main list without an addition: a removal.
      select p.e into v_row from jsonb_array_elements(v_prev->'levels') as p(e)
        where not exists (select 1 from jsonb_array_elements(v_new->'levels') as n(e) where n.e->>'id' = p.e->>'id')
        order by (p.e->>'position')::int limit 1;
      if found then
        v_cause := jsonb_build_object('type', 'delete', 'level_id', v_row.e->>'id', 'level_name', v_row.e->>'name',
                                      'from', (v_row.e->>'position')::int);
      else
        -- Positions shuffled: the level that moved furthest is the one
        -- that was moved; everything else just shifted by one around it.
        select n.e as ne, p.e as pe into v_row
          from jsonb_array_elements(v_new->'levels') as n(e)
          join jsonb_array_elements(v_prev->'levels') as p(e) on p.e->>'id' = n.e->>'id'
          where (p.e->>'position')::int <> (n.e->>'position')::int
          order by abs((n.e->>'position')::int - (p.e->>'position')::int) desc, (n.e->>'position')::int
          limit 1;
        if found then
          v_cause := jsonb_build_object('type', 'move', 'level_id', v_row.ne->>'id', 'level_name', v_row.ne->>'name',
                                        'from', (v_row.pe->>'position')::int, 'to', (v_row.ne->>'position')::int);
        else
          v_cause := jsonb_build_object('type', 'update');
        end if;
      end if;
    end if;
  end if;

  insert into list_snapshots (list_id, actor_id, cause, state)
  values (p_list_id, auth.uid(), v_cause, v_new);
end;
$$;

revoke execute on function public.build_list_state(uuid) from public, anon, authenticated;
revoke execute on function public.snapshot_list(uuid) from public, anon, authenticated;

create or replace function public.queue_list_snapshot()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_list uuid;
  v_key text;
begin
  if tg_op = 'DELETE' then
    if tg_table_name in ('levels', 'legacy_levels') then
      v_list := old.list_id;
    elsif tg_table_name = 'level_victors' then
      select list_id into v_list from levels where id = old.level_id;
    elsif tg_table_name = 'legacy_victors' then
      select list_id into v_list from legacy_levels where id = old.legacy_level_id;
    end if;
  else
    if tg_table_name = 'lists' then
      v_list := new.id;
    elsif tg_table_name in ('levels', 'legacy_levels') then
      v_list := new.list_id;
    elsif tg_table_name = 'level_victors' then
      select list_id into v_list from levels where id = new.level_id;
    elsif tg_table_name = 'legacy_victors' then
      select list_id into v_list from legacy_levels where id = new.legacy_level_id;
    end if;
  end if;

  if v_list is null then
    return null;
  end if;

  -- One snapshot per list per transaction.
  v_key := 'fp.snap_' || replace(v_list::text, '-', '');
  if coalesce(current_setting(v_key, true), '') = '1' then
    return null;
  end if;
  perform set_config(v_key, '1', true);

  perform public.snapshot_list(v_list);
  return null;
end;
$$;

drop trigger if exists lists_snapshot on lists;
create constraint trigger lists_snapshot after insert or update on lists
  deferrable initially deferred for each row execute function public.queue_list_snapshot();
drop trigger if exists levels_snapshot on levels;
create constraint trigger levels_snapshot after insert or update or delete on levels
  deferrable initially deferred for each row execute function public.queue_list_snapshot();
drop trigger if exists level_victors_snapshot on level_victors;
create constraint trigger level_victors_snapshot after insert or update or delete on level_victors
  deferrable initially deferred for each row execute function public.queue_list_snapshot();
drop trigger if exists legacy_levels_snapshot on legacy_levels;
create constraint trigger legacy_levels_snapshot after insert or update or delete on legacy_levels
  deferrable initially deferred for each row execute function public.queue_list_snapshot();
drop trigger if exists legacy_victors_snapshot on legacy_victors;
create constraint trigger legacy_victors_snapshot after insert or update or delete on legacy_victors
  deferrable initially deferred for each row execute function public.queue_list_snapshot();

-- Existing lists start their history now: one baseline snapshot each.
insert into list_snapshots (list_id, cause, state)
select l.id, jsonb_build_object('type', 'baseline'), public.build_list_state(l.id)
from lists l
where not exists (select 1 from list_snapshots s where s.list_id = l.id);

-- A level's placement history: one row per snapshot where its status
-- (on the list / legacy / gone) or position changed, with the cause.
create or replace function public.get_level_history(p_list_id uuid, p_level_id uuid)
returns table(at timestamptz, status text, pos int, prev_status text, prev_pos int, cause jsonb)
language sql
stable
security invoker
set search_path = public
as $$
  with s as (
    select sn.id, sn.created_at, sn.cause,
      (select (e->>'position')::int from jsonb_array_elements(sn.state->'levels') e
        where e->>'id' = p_level_id::text) as pos,
      exists (select 1 from jsonb_array_elements(sn.state->'legacy') e
        where e->>'id' = p_level_id::text) as in_legacy
    from list_snapshots sn
    where sn.list_id = p_list_id
  ), t as (
    select id, created_at, cause, pos,
      case when pos is not null then 'active' when in_legacy then 'legacy' else 'absent' end as status
    from s
  ), u as (
    select *,
      lag(status) over w as prev_status,
      lag(pos) over w as prev_pos
    from t
    window w as (order by created_at, id)
  )
  select created_at, status, pos, prev_status, prev_pos, cause
  from u
  where (status is distinct from prev_status or pos is distinct from prev_pos)
    and not (status = 'absent' and coalesce(prev_status, 'absent') = 'absent')
  order by created_at, id;
$$;

-- Completions dropdown for the time machine: the verifier and victors a
-- level had as of p_at, per that moment's snapshot.
create or replace function public.get_level_completions_at(p_list_id uuid, p_level_id uuid, p_at timestamptz)
returns table(role text, user_id uuid, username text, video_url text)
language sql
security definer
set search_path = public
stable
as $$
  with snap as (
    select s.state from list_snapshots s
    join lists l on l.id = s.list_id
    where s.list_id = p_list_id and s.created_at <= p_at
    order by s.created_at desc, s.id desc limit 1
  ), lvl as (
    select e from snap, jsonb_array_elements(snap.state->'levels') e
    where e->>'id' = p_level_id::text
  )
  select role, user_id, username, video_url from (
    select 'verifier'::text as role, p.id as user_id, p.username,
      case when r.video_private then null else r.video_url end as video_url,
      0 as sort_order, 0::bigint as ord
    from lvl
    join profiles p on p.id = (lvl.e->>'verifier_id')::uuid
    left join levels cur on cur.id = p_level_id and cur.verifier_id = p.id
    left join records r on r.id = cur.verifier_record_id

    union all

    select 'victor'::text, p.id, p.username,
      case when r.video_private then null else r.video_url end,
      1, v.ord
    from lvl
    cross join lateral jsonb_array_elements_text(lvl.e->'victors') with ordinality as v(uid, ord)
    join profiles p on p.id = v.uid::uuid
    left join level_victors cur on cur.level_id = p_level_id and cur.user_id = p.id
    left join records r on r.id = cur.record_id
  ) combined
  order by sort_order, ord;
$$;

-- ============================================================
-- FIX: PUSHING A LEVEL TO LEGACY FAILED WITH AN RLS VIOLATION
-- add_level ran as SECURITY INVOKER, so its archive step's inserts into
-- legacy_levels / legacy_victors ran as the calling editor — and those
-- tables only have SELECT policies (on purpose: clients must never write
-- them directly). Result: "new row violates row-level security policy
-- for table legacy_levels" whenever an add overflowed target_size.
--
-- Fix: add_level becomes SECURITY DEFINER with an explicit owner/editor
-- check up front (since RLS no longer gates it).
--
-- Also: positions are now validated instead of silently clamped. A level
-- can only be placed at 1..min(level count + 1, target_size) when added,
-- or 1..min(level count, target_size) when edited — never outside the
-- list's range.
-- ============================================================
create or replace function public.add_level(
  p_list_id uuid,
  p_position int,
  p_name text,
  p_difficulty text,
  p_verifier_id uuid,
  p_publisher text,
  p_points numeric,
  p_image_url text,
  p_description text default ''
) returns levels
language plpgsql
security definer
set search_path = public
as $$
declare
  v_count int;
  v_target_size int;
  v_max_pos int;
  v_pos int;
  v_new_level levels;
  v_pushed_id uuid;
begin
  if auth.uid() is null or not public.is_list_owner_or_editor(p_list_id, auth.uid()) then
    raise exception 'only the list owner or an editor can add levels';
  end if;

  select target_size into v_target_size from lists where id = p_list_id for update;
  if v_target_size is null then
    raise exception 'list not found';
  end if;

  select count(*) into v_count from levels where list_id = p_list_id;
  v_max_pos := least(v_count + 1, v_target_size);
  v_pos := coalesce(p_position, v_max_pos);

  if v_pos < 1 or v_pos > v_max_pos then
    raise exception 'position must be between 1 and %', v_max_pos;
  end if;

  update levels set position = position + 100000
    where list_id = p_list_id and position >= v_pos;
  update levels set position = position - 100000 + 1
    where list_id = p_list_id and position >= 100000;

  insert into levels (list_id, name, difficulty, verifier_id, publisher, points, position, image_url, best_rank, description)
  values (p_list_id, p_name, p_difficulty, p_verifier_id, p_publisher, p_points, v_pos, p_image_url, v_pos, coalesce(p_description, ''))
  returning * into v_new_level;

  -- Archive everything past target_size (normally exactly one level).
  for v_pushed_id in
    select id from levels where list_id = p_list_id and position > v_target_size order by position
  loop
    insert into legacy_levels (id, list_id, name, difficulty, verifier_id, publisher, points, best_rank, pushed_off_by, verifier_record_id)
    select id, list_id, name, difficulty, verifier_id, publisher, points, best_rank, p_name, verifier_record_id
    from levels where id = v_pushed_id;

    insert into legacy_victors (legacy_level_id, user_id, record_id)
    select level_id, user_id, record_id from level_victors where level_id = v_pushed_id;

    delete from levels where id = v_pushed_id;
  end loop;

  return v_new_level;
end;
$$;

create or replace function public.update_level(
  p_level_id uuid,
  p_position int,
  p_name text,
  p_difficulty text,
  p_verifier_id uuid,
  p_publisher text,
  p_points numeric,
  p_image_url text,
  p_description text default ''
) returns levels
language plpgsql
security invoker
as $$
declare
  v_list_id uuid;
  v_old_pos int;
  v_count int;
  v_target_size int;
  v_max_pos int;
  v_pos int;
  v_updated levels;
begin
  select list_id, position into v_list_id, v_old_pos from levels where id = p_level_id;
  if v_list_id is null then
    raise exception 'level not found';
  end if;

  select target_size into v_target_size from lists where id = v_list_id;
  select count(*) into v_count from levels where list_id = v_list_id;
  v_max_pos := least(v_count, v_target_size);
  v_pos := coalesce(p_position, v_old_pos);

  if v_pos < 1 or v_pos > v_max_pos then
    raise exception 'position must be between 1 and %', v_max_pos;
  end if;

  if v_pos <> v_old_pos then
    update levels set position = -1 where id = p_level_id;

    if v_pos < v_old_pos then
      update levels set position = position + 100000
        where list_id = v_list_id and position >= v_pos and position < v_old_pos;
      update levels set position = position - 100000 + 1
        where list_id = v_list_id and position >= 100000;
    else
      update levels set position = position + 100000
        where list_id = v_list_id and position > v_old_pos and position <= v_pos;
      update levels set position = position - 100000 - 1
        where list_id = v_list_id and position >= 100000;
    end if;
  end if;

  update levels
    set name = p_name,
        difficulty = p_difficulty,
        verifier_id = p_verifier_id,
        publisher = p_publisher,
        points = p_points,
        position = v_pos,
        image_url = p_image_url,
        description = coalesce(p_description, ''),
        best_rank = least(best_rank, v_pos),
        verifier_record_id = case when verifier_id is distinct from p_verifier_id then null else verifier_record_id end
    where id = p_level_id
    returning * into v_updated;

  return v_updated;
end;
$$;

-- ============================================================
-- FIX: REMOVING A LEVEL FAILED WHEN IT HAD RECORDS
-- records.level_id referenced levels with no ON DELETE action, so
-- deleting a level that had any records (pushing it to legacy or a manual
-- delete) failed with "violates foreign key constraint
-- records_level_id_fkey".
--
-- Fix: before a level is deleted, copy its name into records.level_name
-- so the record feed still shows it, then let the FK set level_id to null.
-- ============================================================
create or replace function public.preserve_record_level_name()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  update records
    set level_name = coalesce(level_name, old.name)
    where level_id = old.id;
  return old;
end;
$$;

drop trigger if exists levels_preserve_record_level_name on levels;
create trigger levels_preserve_record_level_name
  before delete on levels
  for each row execute function public.preserve_record_level_name();

alter table records drop constraint if exists records_level_id_fkey;
alter table records
  add constraint records_level_id_fkey
  foreign key (level_id) references levels(id) on delete set null;
