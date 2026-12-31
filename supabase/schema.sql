-- =====================================================================
--  Golf game — Supabase schema (leaderboard + accounts + tournaments)
--  Run this whole file in the Supabase SQL editor (one shot).
--  Matches the REST calls in game.js (rounds, profiles, tournaments,
--  tournament_rounds). Anon key is public; RLS below is what protects data.
-- =====================================================================

-- ---------- PROFILES: one row per account (id = auth.uid()) ----------
create table if not exists profiles (
  id           uuid primary key references auth.users(id) on delete cascade,
  display_name text,
  is_admin     boolean not null default false,
  created_at   timestamptz default now()
);

alter table profiles enable row level security;

-- anyone may read display names (leaderboard shows them)
create policy "profiles read"   on profiles for select using (true);
-- a user may create only their own profile row
create policy "profiles insert" on profiles for insert with check (auth.uid() = id);
-- a user may edit only their own row (and cannot grant themselves admin:
-- is_admin is left out of client PATCHes; flip it manually in the dashboard)
create policy "profiles update" on profiles for update using (auth.uid() = id);

-- ---------- ROUNDS: regular leaderboard, one row per finished round ----------
create table if not exists rounds (
  id          uuid primary key default gen_random_uuid(),
  name        text not null,          -- display name at time of submit
  user_id     uuid references auth.users(id) on delete set null,  -- null for guests
  course_id   text not null,
  hole_count  int,
  strokes     int,
  to_par      int,
  putts       int,
  gir         int,                    -- greens in regulation
  fir         int,                    -- fairways hit
  fir_holes   int,                    -- fairways attempted (denominator)
  prox_ft     int,                    -- avg approach proximity, feet
  created_at  timestamptz default now()
);

alter table rounds enable row level security;

create policy "rounds read"  on rounds for select using (true);
-- guests may post (user_id null); logged-in posts must own their user_id
create policy "rounds write" on rounds for insert
  with check (user_id is null or user_id = auth.uid());

create index if not exists rounds_course_idx on rounds (course_id, to_par);

-- ---------- TOURNAMENTS: async multi-round events ----------
create table if not exists tournaments (
  id            uuid primary key default gen_random_uuid(),
  name          text not null,
  course_id     text not null,
  r1r2_opens    timestamptz not null,
  r1r2_deadline timestamptz not null,
  r3r4_opens    timestamptz,
  r3r4_deadline timestamptz,
  created_by    text,
  created_at    timestamptz default now()
);

alter table tournaments enable row level security;

create policy "tournaments read"   on tournaments for select using (true);
-- only admins may create tournaments (server-enforced)
create policy "tournaments insert" on tournaments for insert with check (
  exists (select 1 from profiles p where p.id = auth.uid() and p.is_admin)
);

-- ---------- TOURNAMENT_ROUNDS: one row per player per round ----------
create table if not exists tournament_rounds (
  id            uuid primary key default gen_random_uuid(),
  tournament_id uuid references tournaments(id) on delete cascade,
  player_name   text not null,
  user_id       uuid references auth.users(id) on delete set null,
  round_num     int  not null check (round_num between 1 and 4),
  strokes       int,
  to_par        int,
  putts         int,
  gir           int,
  fir           int,
  fir_holes     int,
  prox_ft       int,
  submitted_at  timestamptz default now(),
  unique (tournament_id, player_name, round_num)
);

alter table tournament_rounds enable row level security;

create policy "trounds read"  on tournament_rounds for select using (true);
create policy "trounds write" on tournament_rounds for insert
  with check (user_id is null or user_id = auth.uid());

-- =====================================================================
--  Make yourself admin AFTER you sign in once (so the profile exists):
--    update profiles set is_admin = true
--      where id = (select id from auth.users where email = 'you@example.com');
-- =====================================================================

-- ---------- GAME_SETTINGS: single global-defaults row, admin-editable ----------
-- One row (id=1) holding the default aid toggles every player loads with.
-- Admins edit it from the in-game Admin panel; tournaments snapshot it.
create table if not exists game_settings (
  id          int primary key default 1,
  settings    jsonb not null default '{}'::jsonb,
  updated_at  timestamptz default now(),
  constraint game_settings_singleton check (id = 1)
);

alter table game_settings enable row level security;

create policy "settings read"   on game_settings for select using (true);
create policy "settings insert" on game_settings for insert with check (
  exists (select 1 from profiles p where p.id = auth.uid() and p.is_admin));
create policy "settings update" on game_settings for update using (
  exists (select 1 from profiles p where p.id = auth.uid() and p.is_admin));

insert into game_settings (id, settings) values (1, '{}'::jsonb)
  on conflict (id) do nothing;

-- per-tournament frozen conditions (snapshot of the toggle defaults at creation)
alter table tournaments add column if not exists settings jsonb;

-- ---------- ADMIN MANAGEMENT: edit/delete tournaments, DQ players ----------
-- The management screen needs admins to UPDATE/DELETE tournaments and remove
-- players' rounds. (tournament_rounds.tournament_id is ON DELETE CASCADE, so
-- deleting a tournament drops its rounds automatically.)
create policy "tournaments admin update" on tournaments for update using (
  exists (select 1 from profiles p where p.id = auth.uid() and p.is_admin));
create policy "tournaments admin delete" on tournaments for delete using (
  exists (select 1 from profiles p where p.id = auth.uid() and p.is_admin));
create policy "trounds admin delete" on tournament_rounds for delete using (
  exists (select 1 from profiles p where p.id = auth.uid() and p.is_admin));

-- =====================================================================
--  MATCHES: live, code-based head-to-head games with friends.
--  One person starts a match (gets a short code), others join with it,
--  the host picks course + settings + length and presses Begin. Everyone
--  then races the same course; standings update by polling (no Realtime).
--  Casual + ephemeral, so RLS is permissive (anon key is public; the only
--  gate is knowing the 6-char code). No sensitive data lives here.
-- =====================================================================
create table if not exists matches (
  id           uuid primary key default gen_random_uuid(),
  code         text unique not null,          -- 6-char join code (ambiguous chars dropped)
  host_name    text,
  host_user_id uuid references auth.users(id) on delete set null,
  course_id    text,                          -- null until host picks at Begin
  hole_count   int,                           -- 9 or 18, set at Begin
  settings     jsonb,                         -- aid-toggle snapshot, frozen at Begin
  status       text not null default 'lobby', -- 'lobby' | 'live' | 'done'
  created_at   timestamptz default now(),
  started_at   timestamptz
);
alter table matches enable row level security;
create policy "matches read"   on matches for select using (true);
create policy "matches write"  on matches for insert with check (true);
create policy "matches update" on matches for update using (true);

create table if not exists match_players (
  id           uuid primary key default gen_random_uuid(),
  match_id     uuid references matches(id) on delete cascade,
  user_id      uuid references auth.users(id) on delete set null,
  player_name  text not null,
  score        int not null default 0,        -- to-par so far
  holes_played int not null default 0,
  finished     boolean not null default false,
  joined_at    timestamptz default now(),
  updated_at   timestamptz default now(),
  unique (match_id, player_name)
);
alter table match_players enable row level security;
create policy "mplayers read"   on match_players for select using (true);
create policy "mplayers write"  on match_players for insert
  with check (user_id is null or user_id = auth.uid());
create policy "mplayers update" on match_players for update using (true);
create index if not exists match_players_match_idx on match_players (match_id);

-- ---------- MATCH PLAY: 1v1 format + live per-shot opponent state ----------
-- format=stroke is the original score race; format=match is hole-by-hole 1v1
-- (holes won/halved, closeout). The cur_* columns carry each player's live
-- shot state so the opponent panel can show hole/strokes/distance/lie, and so
-- advisory "honors" (who's farthest from the pin) can be displayed.
alter table matches add column if not exists format text not null default 'stroke'; -- 'stroke' | 'match'

alter table match_players add column if not exists hole_scores jsonb not null default '{}'::jsonb; -- {holeNum: strokes}
alter table match_players add column if not exists cur_hole    int;
alter table match_players add column if not exists cur_strokes int not null default 0;
alter table match_players add column if not exists cur_to_pin  int;     -- yards ball->pin at rest; -1 when holed/NA
alter table match_players add column if not exists cur_lie     text;
alter table match_players add column if not exists cur_at_rest boolean not null default true; -- false while ball moving
alter table match_players add column if not exists cur_updated timestamptz;

-- ---------- LIVE (synchronous) match play ----------
-- Opt-in per match: enforce honors/away turn order, render the opponent's ball,
-- and replay each shot as an arc on the watcher's screen. cur_x/cur_y carry the
-- ball's world coords at rest; cur_shot is the last shot broadcast (arc tween).
alter table matches add column if not exists live boolean not null default false; -- synchronous turn-based match

alter table match_players add column if not exists cur_x    double precision; -- ball world x at rest
alter table match_players add column if not exists cur_y    double precision; -- ball world y at rest
alter table match_players add column if not exists cur_shot jsonb;            -- {seq,hole,fromX,fromY,toX,toY,durMs,peak,lie}

-- ---------- Realtime: push row changes to the live-match clients ----------
-- The game subscribes to postgres_changes on these tables; enable replication so
-- those events fire. (Safe to re-run; "already member" just errors harmlessly.)
alter publication supabase_realtime add table public.match_players;
alter publication supabase_realtime add table public.matches;

-- =====================================================================
--  FRIENDS: unique-handle friend graph (request -> accept), plus direct
--  match invites. profiles.username is the searchable handle (display_name
--  stays a non-unique label). Each friendship/invite is visible only to the
--  two parties (unlike the world-readable leaderboard tables above).
-- =====================================================================

-- searchable, unique handle. App lowercases before write; format enforced here.
alter table profiles add column if not exists username text unique;
do $$ begin
  alter table profiles add constraint username_fmt
    check (username is null or username ~ '^[a-z0-9_]{3,16}$');
exception when duplicate_object then null; end $$;

-- ---------- FRIENDSHIPS: one row per relationship (requester -> addressee) ----------
create table if not exists friendships (
  id         uuid primary key default gen_random_uuid(),
  requester  uuid not null references auth.users(id) on delete cascade,
  addressee  uuid not null references auth.users(id) on delete cascade,
  status     text not null default 'pending',   -- 'pending' | 'accepted'
  created_at timestamptz default now(),
  updated_at timestamptz default now(),
  unique (requester, addressee),
  check (requester <> addressee)
);
alter table friendships enable row level security;
-- only the two parties can see the row
create policy "fr select" on friendships for select
  using (auth.uid() = requester or auth.uid() = addressee);
-- only the requester creates, and only as a pending request
create policy "fr insert" on friendships for insert
  with check (auth.uid() = requester and status = 'pending');
-- addressee accepts (pending -> accepted); requester may also edit their own row
create policy "fr update" on friendships for update
  using (auth.uid() = addressee or auth.uid() = requester);
-- either party can unfriend / decline / cancel
create policy "fr delete" on friendships for delete
  using (auth.uid() = requester or auth.uid() = addressee);
create index if not exists friendships_addressee_idx on friendships (addressee);
create index if not exists friendships_requester_idx on friendships (requester);

-- ---------- MATCH_INVITES: direct match invites between friends ----------
-- No realtime/push: the Friends screen polls for pending invites and joins by
-- the 6-char code (reusing the normal match-join flow).
create table if not exists match_invites (
  id         uuid primary key default gen_random_uuid(),
  match_id   uuid references matches(id) on delete cascade,
  code       text not null,                       -- the match's 6-char join code
  from_user  uuid not null references auth.users(id) on delete cascade,
  to_user    uuid not null references auth.users(id) on delete cascade,
  status     text not null default 'pending',     -- 'pending' | 'accepted' | 'declined'
  created_at timestamptz default now()
);
alter table match_invites enable row level security;
create policy "mi select" on match_invites for select
  using (auth.uid() = from_user or auth.uid() = to_user);
create policy "mi insert" on match_invites for insert
  with check (auth.uid() = from_user);
create policy "mi update" on match_invites for update
  using (auth.uid() = to_user or auth.uid() = from_user);
create index if not exists match_invites_to_idx on match_invites (to_user, status);

-- =====================================================================
--  QUICK MATCH: chess.com-style open matchmaking. A player enqueues with a
--  format (match/stroke) + length (9/18) + their handicap (the pairing rating,
--  like Elo). The find_quick_match RPC atomically pairs the oldest compatible
--  waiter within a handicap band, creating a `matches` row + both player rows.
--  If nobody's waiting the client widens the band, then falls back to a local
--  CPU (no DB row). Guests allowed (default handicap); RLS permissive like
--  `matches` — the pool is public, nothing sensitive lives here.
-- =====================================================================
create table if not exists match_queue (
  id               uuid primary key default gen_random_uuid(),
  user_id          uuid references auth.users(id) on delete cascade,  -- null for guests
  player_name      text not null,
  handicap         numeric not null default 18,
  format           text not null default 'match',   -- 'match' | 'stroke'
  hole_count       int  not null default 18,         -- 9 | 18
  status           text not null default 'waiting',  -- 'waiting' | 'matched' | 'cancelled'
  matched_match_id uuid references matches(id) on delete set null,
  enqueued_at      timestamptz default now()
);
alter table match_queue enable row level security;
create policy "mq read"   on match_queue for select using (true);
create policy "mq write"  on match_queue for insert with check (true);
create policy "mq update" on match_queue for update using (true);
create index if not exists match_queue_wait_idx
  on match_queue (format, hole_count, status, enqueued_at);
alter publication supabase_realtime add table public.match_queue;

-- handicap = the pairing rating (best-8-of-20 to-par), refreshed client-side
-- after each logged-in round.
alter table profiles add column if not exists handicap numeric;

-- Atomic pairing: lock the oldest compatible waiter with FOR UPDATE SKIP LOCKED
-- (so two simultaneous callers can't grab the same partner), spin up the match
-- + both player rows, mark the partner's queue row matched, return the match id.
-- Returns null when no partner in band → caller enqueues itself and polls.
-- p_exclude = the caller's own queue-row id (once enqueued) so a GUEST (no
-- user_id to key off) can't be paired with itself → duplicate-name insert 409.
-- Re-run this block in the SQL editor if you baked the original 6-arg version.
drop function if exists find_quick_match(uuid, text, numeric, text, int, numeric);
create or replace function find_quick_match(
  p_user uuid, p_name text, p_hcp numeric,
  p_format text, p_holes int, p_band numeric, p_exclude uuid default null
) returns uuid language plpgsql security definer as $$
declare v_partner match_queue; v_match uuid; v_code text;
begin
  select * into v_partner from match_queue
   where status = 'waiting' and format = p_format and hole_count = p_holes
     and (p_user is null or user_id is distinct from p_user)
     and (p_exclude is null or id <> p_exclude)
     and abs(handicap - p_hcp) <= p_band
   order by enqueued_at asc
   for update skip locked limit 1;

  if v_partner.id is null then return null; end if;

  v_code := upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 6));
  insert into matches(code, host_name, host_user_id, status, format, live)
    values (v_code, v_partner.player_name, v_partner.user_id,
            'lobby', p_format, p_format = 'match')
    returning id into v_match;
  insert into match_players(match_id, user_id, player_name)
    values (v_match, v_partner.user_id, v_partner.player_name),
           (v_match, p_user, p_name);
  update match_queue set status = 'matched', matched_match_id = v_match
    where id = v_partner.id;
  return v_match;
end $$;

grant execute on function find_quick_match(uuid, text, numeric, text, int, numeric, uuid)
  to anon, authenticated;

-- =====================================================================
--  Hardening (2026-07-04) — apply in the Supabase SQL editor
-- =====================================================================
-- WHY: matches / match_players / match_queue use permissive `update using(true)`
-- so GUEST players (no auth.uid(), anon key) can drive live match + queue state.
-- That is intentional for guest-first play, but it also means anyone holding the
-- public anon key can rewrite those rows. We CANNOT identity-scope the UPDATE to
-- auth.uid() without breaking guests. So we do two safe things now:
--   (1) bound the SHAPE of the data with CHECK constraints, so the worst abuse
--       (giant strings, garbage status, absurd scores) is rejected outright;
--   (2) leave the Phase-2 scaffold (below) for a match-code-as-secret RPC that
--       would let us drop the blanket UPDATE entirely.
-- All wrapped so re-running is a no-op.

do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'mplayers_name_len') then
    alter table match_players add constraint mplayers_name_len
      check (char_length(player_name) between 1 and 24);
  end if;
  if not exists (select 1 from pg_constraint where conname = 'mplayers_score_rng') then
    alter table match_players add constraint mplayers_score_rng
      check (score between -200 and 200 and holes_played between 0 and 18
             and cur_strokes between 0 and 40);
  end if;
  if not exists (select 1 from pg_constraint where conname = 'matches_hostname_len') then
    alter table matches add constraint matches_hostname_len
      check (host_name is null or char_length(host_name) <= 24);
  end if;
  if not exists (select 1 from pg_constraint where conname = 'matches_status_enum') then
    alter table matches add constraint matches_status_enum
      check (status in ('lobby','live','done'));
  end if;
  if not exists (select 1 from pg_constraint where conname = 'matches_format_enum') then
    alter table matches add constraint matches_format_enum
      check (format in ('stroke','match'));
  end if;
  if not exists (select 1 from pg_constraint where conname = 'matches_holes_rng') then
    alter table matches add constraint matches_holes_rng
      check (hole_count is null or hole_count in (9,18));
  end if;
  if not exists (select 1 from pg_constraint where conname = 'mq_name_len') then
    alter table match_queue add constraint mq_name_len
      check (char_length(player_name) between 1 and 24);
  end if;
  if not exists (select 1 from pg_constraint where conname = 'mq_status_enum') then
    alter table match_queue add constraint mq_status_enum
      check (status in ('waiting','matched','cancelled'));
  end if;
  if not exists (select 1 from pg_constraint where conname = 'mq_hcp_rng') then
    alter table match_queue add constraint mq_hcp_rng
      check (handicap between -30 and 60);
  end if;
end $$;

-- Self-serve account + data deletion (right-to-erasure; called by the app's
-- "Delete account & data" button via /rest/v1/rpc/delete_account). Runs as a
-- single privileged transaction so it can also remove the auth user; the client
-- falls back to deleting its own rows under RLS if this RPC isn't present.
create or replace function delete_account() returns void
  language plpgsql security definer set search_path = public, auth as $$
begin
  if auth.uid() is null then
    raise exception 'not authenticated';
  end if;
  delete from rounds            where user_id = auth.uid();
  delete from tournament_rounds where user_id = auth.uid();
  update match_players set user_id = null where user_id = auth.uid();
  delete from profiles          where id = auth.uid();
  delete from auth.users        where id = auth.uid();
end $$;
revoke all on function delete_account() from public, anon;
grant execute on function delete_account() to authenticated;

-- =====================================================================
--  BOOKINGS + ENTITLEMENTS: "book a real tee time -> unlock that course"
--  (PRODUCT_STRATEGY.md §4). booking-engine (Supabase Edge Function) writes
--  `bookings` with the service-role key after a provider confirms, then
--  PATCHes the booker's profiles.entitlements so the unlock syncs across
--  devices. Guests (no auth.uid()) still unlock locally via golf.entitlements
--  in localStorage — entitlements here is purely the cross-device mirror.
-- =====================================================================
alter table profiles add column if not exists entitlements jsonb not null default '{}'::jsonb;
-- shape: { courses: { "<courseId>": { via: "booking", bookingId, at } } }
-- Client already reads/writes this shape locally (golf.entitlements) — see
-- getEntitlements()/purchasedCourse() in game.js. This column just mirrors it.

create table if not exists bookings (
  id            uuid primary key default gen_random_uuid(),
  user_id       uuid references auth.users(id) on delete set null,  -- null for guest bookings
  course_id     text not null,
  course_name   text,
  provider      text not null,                 -- 'mock' | 'golfnow' | 'lightspeed' | ...
  provider_ref  text,                           -- provider's own booking id, if any
  bookable      boolean not null default false, -- true = provider completed booking; false = deep-link-out only
  tee_time      timestamptz,
  status        text not null default 'pending', -- 'pending' | 'confirmed' | 'redirected' | 'failed' | 'cancelled'
  created_at    timestamptz default now()
);
alter table bookings enable row level security;
-- a booker may read their own bookings; guests (user_id null) have none to read via RLS
-- (their booking lives client-side only) — fine, this table is the sync layer, not the source of truth.
create policy "bookings read own" on bookings for select using (auth.uid() = user_id);
-- writes happen from the booking-engine Edge Function using the service-role key,
-- which bypasses RLS entirely — no insert/update policy needed for anon/authenticated.

-- ---- Phase-2 scaffold (NOT enabled): drop blanket match UPDATE -------------
-- The correct long-term fix is to treat the 6-char match `code` as a shared
-- secret and route all guest writes through a security-definer RPC that checks
-- the caller supplied the right code for the row, e.g.:
--
--   create or replace function match_update(p_code text, p_patch jsonb) ...
--   -- validate p_code matches the row, then apply whitelisted columns
--
-- and then: drop policy "matches update" on matches;  (repeat for the others).
-- Deferred so today's change can't break live guest matches.

-- =====================================================================
--  New match formats: skins + closest-to-pin (ctp), alongside stroke/match
--  (PRODUCT_STRATEGY.md §5/§7.2 — "match play, skins, closest-to-pin...").
--  computeSkins()/computeClosestToPin() live in game.js next to
--  computeMatchPlay(). CTP needs per-hole proximity synced live, hence
--  hole_prox alongside the existing hole_scores.
-- =====================================================================
alter table matches drop constraint if exists matches_format_enum;
alter table matches add constraint matches_format_enum
  check (format in ('stroke', 'match', 'skins', 'ctp'));

alter table match_players add column if not exists hole_prox jsonb not null default '{}'::jsonb; -- {holeNum: yardsToPin}

-- =====================================================================
--  Trash talk: canned-phrase taunts only (fixed picker list client-side,
--  no free text — no moderation surface). Rides the existing match_players
--  realtime subscription; opponent toasts when last_taunt_at changes.
--
--  SUPERSEDED (never had any client code) by match_chat below. A single
--  latest-message slot silently drops the first of two messages sent inside
--  one poll window and carries no history. Left in place rather than dropped
--  so re-running this file stays safe on a live database.
-- =====================================================================
alter table match_players add column if not exists last_taunt    text;
alter table match_players add column if not exists last_taunt_at timestamptz;

-- =====================================================================
--  IN-ROUND CHAT (match_chat) — free-text messages between humans in a
--  match. Bot chat is entirely client-side (BOT_VOICES in game.js) and
--  never touches this table.
--
--  Rides the existing per-match realtime channel (subscribeMatchRealtime);
--  the 3s board poll re-fetches by created_at as a backstop, and the client
--  dedupes on row id so a message can arrive twice and render once.
--
--  MODERATION (App Store 1.2): filter = BEFORE INSERT trigger masking words
--  in chat_banned_words (below); report = chat_reports (review in the
--  dashboard, delete offending match_chat rows); block = client-side, per
--  device (`golf.chatBlocked` in localStorage).
-- =====================================================================
create table if not exists match_chat (
  id          bigint generated by default as identity primary key,
  match_id    uuid not null references matches(id) on delete cascade,
  user_id     uuid references auth.users(id),        -- null for guests
  player_name text not null,
  body        text not null,
  created_at  timestamptz not null default now()
);
create index if not exists match_chat_match_idx on match_chat (match_id, created_at desc);

alter table match_chat enable row level security;

-- Matches themselves are world-readable (see the note at "Hardening" above);
-- chat inside one is no more private than the scoreboard.
drop policy if exists "chat read" on match_chat;
create policy "chat read" on match_chat for select using (true);

-- Guests (user_id null) may post, exactly like the `rounds` insert policy —
-- a logged-in poster can only claim their own uid.
drop policy if exists "chat insert" on match_chat;
create policy "chat insert" on match_chat for insert
  with check (user_id is null or user_id = auth.uid());

alter table match_chat drop constraint if exists chat_body_len;
alter table match_chat add constraint chat_body_len
  check (char_length(body) between 1 and 100);
alter table match_chat drop constraint if exists chat_name_len;
alter table match_chat add constraint chat_name_len
  check (char_length(player_name) between 1 and 24);

-- Push instead of poll (the poll stays as a backstop).
do $$
begin
  alter publication supabase_realtime add table match_chat;
exception
  when duplicate_object then null;
  when undefined_object then null;   -- publication absent on some local setups
end $$;

-- ---------------------------------------------------------------------
--  Chat moderation (App Store Guideline 1.2) — server half.
--  Filter: chat_banned_words + BEFORE INSERT trigger (BEFORE, so the stored
--  row, the REST return=representation body and the Realtime broadcast all
--  carry the masked text). Add a word from the dashboard: insert one
--  lowercase single word into chat_banned_words. No client policies on it.
-- ---------------------------------------------------------------------
create table if not exists chat_banned_words (word text primary key);
alter table chat_banned_words enable row level security;

insert into chat_banned_words (word) values
  ('fuck'),('fucks'),('fucked'),('fucker'),('fuckers'),('fucking'),('motherfucker'),
  ('shit'),('shits'),('shitty'),('bullshit'),('shithead'),
  ('bitch'),('bitches'),('bastard'),('asshole'),('assholes'),('dick'),('dickhead'),
  ('cunt'),('cunts'),('pussy'),('cock'),('cocksucker'),('twat'),('wanker'),
  ('prick'),('slut'),('sluts'),('whore'),('whores'),('douche'),('douchebag'),
  ('piss'),('pissed'),('jackass'),('dumbass'),('retard'),('retarded'),
  ('nigger'),('niggers'),('nigga'),('niggas'),('faggot'),('faggots'),('fag'),('fags'),
  ('dyke'),('tranny'),('chink'),('chinks'),('spic'),('spics'),('kike'),('kikes'),
  ('gook'),('gooks'),('wetback'),('coon'),('coons'),('paki'),('raghead'),
  ('beaner'),('towelhead'),('nazi'),('rapist'),('molester'),('pedo'),('pedophile')
on conflict do nothing;

create or replace function chat_mask(t text) returns text
language plpgsql stable security definer set search_path = public as $$
declare
  w text;
begin
  if t is null then return null; end if;
  for w in select word from chat_banned_words loop
    t := regexp_replace(
           t,
           '\m' || regexp_replace(w, '([\\.^$|?*+()\[\]{}-])', '\\\1', 'g') || '\M',
           repeat('*', char_length(w)),
           'gi');
  end loop;
  return t;
end $$;

create or replace function match_chat_mask_trg() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  new.body        := chat_mask(new.body);
  new.player_name := chat_mask(new.player_name);
  return new;
end $$;

drop trigger if exists match_chat_mask on match_chat;
create trigger match_chat_mask before insert on match_chat
  for each row execute function match_chat_mask_trg();

-- Admin removal of an offending message (dashboard / admin client).
drop policy if exists "chat admin delete" on match_chat;
create policy "chat admin delete" on match_chat for delete
  using (exists (select 1 from profiles p where p.id = auth.uid() and p.is_admin));

-- ---------------------------------------------------------------------
--  Reports. body is a SNAPSHOT (the chat row may be deleted later).
--  No public select: the client MUST POST with `Prefer: return=minimal`.
-- ---------------------------------------------------------------------
create table if not exists chat_reports (
  id               bigint generated by default as identity primary key,
  chat_id          bigint references match_chat(id) on delete set null,
  match_id         uuid,
  reporter_user_id uuid references auth.users(id),   -- null for guests
  reporter_name    text not null,
  reported_user_id uuid,
  reported_name    text not null,
  body             text not null,
  reason           text not null default 'abuse',
  created_at       timestamptz not null default now()
);
alter table chat_reports drop constraint if exists chat_reports_reporter_name_len;
alter table chat_reports add constraint chat_reports_reporter_name_len
  check (char_length(reporter_name) between 1 and 24);
alter table chat_reports drop constraint if exists chat_reports_reported_name_len;
alter table chat_reports add constraint chat_reports_reported_name_len
  check (char_length(reported_name) between 1 and 24);
alter table chat_reports drop constraint if exists chat_reports_body_len;
alter table chat_reports add constraint chat_reports_body_len
  check (char_length(body) between 1 and 200);
alter table chat_reports drop constraint if exists chat_reports_reason_len;
alter table chat_reports add constraint chat_reports_reason_len
  check (char_length(reason) between 1 and 40);

alter table chat_reports enable row level security;

drop policy if exists "chat report insert" on chat_reports;
create policy "chat report insert" on chat_reports for insert
  with check (reporter_user_id is null or reporter_user_id = auth.uid());
drop policy if exists "chat report admin select" on chat_reports;
create policy "chat report admin select" on chat_reports for select
  using (exists (select 1 from profiles p where p.id = auth.uid() and p.is_admin));
drop policy if exists "chat report admin delete" on chat_reports;
create policy "chat report admin delete" on chat_reports for delete
  using (exists (select 1 from profiles p where p.id = auth.uid() and p.is_admin));

-- =====================================================================
--  DAILY 9 — per-hole scores + live percentile (docs/DAILY9_PLAN.md)
--  Apply by hand in the Supabase SQL editor, like the rest of this file.
--
--  One row per player per daily hole, written as each hole is holed. The
--  percentile after hole N compares running totals at the SAME step — the
--  old daily scorebug ranked a partial round against finished 9-hole totals.
--
--  player_key = 'u:<auth uid>' for accounts, 'a:<random device id>' for
--  guests. First write wins (unique + ON CONFLICT DO NOTHING from the client;
--  no update policy), so a hole can't be re-scored.
--
--  `shots` records each stroke's launch inputs (club, aim, power, curve,
--  sliders, dice). Unused today; it is what a server-side replay check would
--  need before any prize contest. Until then these rows are trust-the-client,
--  exactly like `rounds`.
-- =====================================================================
create table if not exists daily_holes (
  id          bigint generated by default as identity primary key,
  day         date not null,
  player_key  text not null,
  user_id     uuid references auth.users(id) on delete set null,
  name        text,
  course_id   text not null,
  step        smallint not null,           -- 0..8: position in the day's 9
  hole_num    smallint not null,           -- real course hole number
  par         smallint not null,
  strokes     smallint not null,
  to_par_cum  smallint not null,           -- running to-par through this step
  shots       jsonb,
  created_at  timestamptz not null default now(),
  unique (day, player_key, step)
);
create index if not exists daily_holes_rank_idx on daily_holes (day, step, to_par_cum);

alter table daily_holes drop constraint if exists daily_holes_sane;
alter table daily_holes add constraint daily_holes_sane check (
  step between 0 and 8 and strokes between 1 and 20 and par between 3 and 6
  and char_length(player_key) between 3 and 64
  and (name is null or char_length(name) <= 24));

alter table daily_holes enable row level security;
drop policy if exists "dh read" on daily_holes;
create policy "dh read" on daily_holes for select using (true);
drop policy if exists "dh insert" on daily_holes;
create policy "dh insert" on daily_holes for insert
  with check (user_id is null or user_id = auth.uid());

-- Where p_cum sits among everyone else's running total at p_step.
-- field excludes the caller (p_player); the client turns it into
-- "better than X%" = (worse + ties/2) / field. hole_avg = field's average
-- to-par on that one hole (the "hardest hole today" number).
create or replace function daily_percentile(p_day date, p_step int, p_cum int, p_player text)
returns table (field int, worse int, ties int, hole_avg numeric)
language sql stable as $$
  select count(*)::int,
         count(*) filter (where to_par_cum > p_cum)::int,
         count(*) filter (where to_par_cum = p_cum)::int,
         round(avg(strokes - par)::numeric, 2)
  from daily_holes
  where day = p_day and step = p_step and player_key <> p_player;
$$;
grant execute on function daily_percentile(date, int, int, text) to anon, authenticated;
