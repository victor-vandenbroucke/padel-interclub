-- =====================================================================
-- SwingLab: accounts, statistieken, vrienden, groepen, klassement en uitdagingen
-- Eenmalig uitvoeren in Supabase: SQL Editor > New query > plakken > Run.
-- Je mag het gerust opnieuw uitvoeren: bestaande gegevens blijven behouden.
-- =====================================================================

create extension if not exists pgcrypto with schema extensions;

-- ---------- Tabellen ----------

-- Profiel: naam, foto, vriendcode en instellingen (die je op al je toestellen terugkrijgt)
create table if not exists public.profiles (
  id                  uuid primary key references auth.users (id) on delete cascade,
  display_name        text not null default 'Speler' check (char_length(display_name) between 1 and 40),
  avatar_url          text check (avatar_url is null or char_length(avatar_url) < 500),
  friend_code         text not null unique default upper(substr(encode(extensions.gen_random_bytes(6), 'hex'), 1, 6)),
  settings            jsonb not null default '{}'::jsonb,
  settings_updated_at timestamptz not null default now(),
  created_at          timestamptz not null default now()
);

-- Statistieken per toestel: elk toestel schrijft alleen zijn eigen rij, de app telt ze op
create table if not exists public.device_stats (
  user_id    uuid not null references auth.users (id) on delete cascade,
  device_id  text not null check (char_length(device_id) between 8 and 64),
  stats      jsonb not null,
  updated_at timestamptz not null default now(),
  primary key (user_id, device_id)
);

-- Vrienden: een verzoek (pending) wordt een vriendschap (accepted) zodra de ander het aanvaardt
create table if not exists public.friendships (
  requester  uuid not null references auth.users (id) on delete cascade,
  addressee  uuid not null references auth.users (id) on delete cascade,
  status     text not null default 'pending' check (status in ('pending', 'accepted')),
  created_at timestamptz not null default now(),
  primary key (requester, addressee),
  check (requester <> addressee)
);

-- Clubs of groepen, met een code om lid te worden
create table if not exists public.groups (
  id         uuid primary key default gen_random_uuid(),
  name       text not null check (char_length(name) between 1 and 60),
  code       text not null unique default upper(substr(encode(extensions.gen_random_bytes(6), 'hex'), 1, 6)),
  created_by uuid references auth.users (id) on delete set null,
  created_at timestamptz not null default now()
);

create table if not exists public.group_members (
  group_id  uuid not null references public.groups (id) on delete cascade,
  user_id   uuid not null references auth.users (id) on delete cascade,
  joined_at timestamptz not null default now(),
  primary key (group_id, user_id)
);

-- Scores van tv-rondes, voor het klassement
create table if not exists public.scores (
  id           bigint generated always as identity primary key,
  user_id      uuid not null default auth.uid() references auth.users (id) on delete cascade,
  sport        text not null check (sport in ('padel', 'tennis', 'pickleball')),
  drill        text not null check (char_length(drill) <= 20),
  level        text not null check (level in ('rustig', 'normaal', 'snel')),
  score        integer not null check (score between 0 and 99999),
  perfect      integer check (perfect between 0 and 50),
  good         integer check (good between 0 and 50),
  miss         integer check (miss between 0 and 50),
  outs         integer check (outs between 0 and 50),
  best_speed   integer check (best_speed between 0 and 300),
  challenge_id uuid,
  created_at   timestamptz not null default now()
);
create index if not exists scores_lookup on public.scores (sport, drill, level, created_at desc);

-- Uitdagingen: allebei een ronde van dezelfde training spelen, de hoogste score wint
create table if not exists public.challenges (
  id               uuid primary key default gen_random_uuid(),
  challenger       uuid not null default auth.uid() references auth.users (id) on delete cascade,
  opponent         uuid not null references auth.users (id) on delete cascade,
  sport            text not null check (sport in ('padel', 'tennis', 'pickleball')),
  drill            text not null check (char_length(drill) <= 20),
  level            text not null check (level in ('rustig', 'normaal', 'snel')),
  challenger_score integer,
  opponent_score   integer,
  status           text not null default 'open' check (status in ('open', 'declined', 'done')),
  created_at       timestamptz not null default now(),
  check (challenger <> opponent)
);

-- ---------- Hulpfuncties (veilig, zonder elkaar eindeloos aan te roepen) ----------

create or replace function public.are_friends(a uuid, b uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from friendships
    where status = 'accepted'
      and ((requester = a and addressee = b) or (requester = b and addressee = a))
  );
$$;

create or replace function public.share_group(a uuid, b uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from group_members m1 join group_members m2 on m1.group_id = m2.group_id
    where m1.user_id = a and m2.user_id = b
  );
$$;

create or replace function public.is_member(g uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from group_members where group_id = g and user_id = auth.uid());
$$;

-- Mag ik deze speler zien? Jezelf, vrienden, groepsgenoten en wie je een vriendschapsverzoek stuurde of kreeg
create or replace function public.can_see(other uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select other = auth.uid()
      or are_friends(auth.uid(), other)
      or share_group(auth.uid(), other)
      or exists (
        select 1 from friendships
        where (requester = auth.uid() and addressee = other)
           or (requester = other and addressee = auth.uid())
      );
$$;

-- Nieuw account: maak meteen een profiel aan
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into profiles (id, display_name)
  values (new.id, left(coalesce(nullif(trim(new.raw_user_meta_data ->> 'display_name'), ''), 'Speler'), 40))
  on conflict (id) do nothing;
  return new;
end;
$$;
drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- ---------- Acties die de app oproept ----------

-- Vriend toevoegen met een vriendcode. Had die persoon jou al gevraagd, dan zijn jullie meteen vrienden.
create or replace function public.add_friend(p_code text) returns text
language plpgsql security definer set search_path = public as $$
declare
  me uuid := auth.uid();
  them uuid;
  them_name text;
begin
  if me is null then raise exception 'not_logged_in'; end if;
  select id, display_name into them, them_name from profiles where friend_code = upper(trim(p_code));
  if them is null then raise exception 'code_not_found'; end if;
  if them = me then raise exception 'own_code'; end if;
  if exists (select 1 from friendships where requester = them and addressee = me) then
    update friendships set status = 'accepted' where requester = them and addressee = me;
    return them_name;
  end if;
  insert into friendships (requester, addressee) values (me, them) on conflict do nothing;
  return them_name;
end;
$$;

create or replace function public.accept_friend(p_requester uuid) returns void
language sql security definer set search_path = public as $$
  update friendships set status = 'accepted' where requester = p_requester and addressee = auth.uid();
$$;

create or replace function public.remove_friend(p_other uuid) returns void
language sql security definer set search_path = public as $$
  delete from friendships
  where (requester = auth.uid() and addressee = p_other) or (requester = p_other and addressee = auth.uid());
$$;

create or replace function public.create_group(p_name text) returns text
language plpgsql security definer set search_path = public as $$
declare g groups;
begin
  if auth.uid() is null then raise exception 'not_logged_in'; end if;
  insert into groups (name, created_by) values (left(trim(p_name), 60), auth.uid()) returning * into g;
  insert into group_members (group_id, user_id) values (g.id, auth.uid());
  return g.code;
end;
$$;

create or replace function public.join_group(p_code text) returns text
language plpgsql security definer set search_path = public as $$
declare g groups;
begin
  if auth.uid() is null then raise exception 'not_logged_in'; end if;
  select * into g from groups where code = upper(trim(p_code));
  if g.id is null then raise exception 'code_not_found'; end if;
  insert into group_members (group_id, user_id) values (g.id, auth.uid()) on conflict do nothing;
  return g.name;
end;
$$;

create or replace function public.leave_group(p_group uuid) returns void
language sql security definer set search_path = public as $$
  delete from group_members where group_id = p_group and user_id = auth.uid();
  delete from groups where id = p_group and not exists (select 1 from group_members where group_id = p_group);
$$;

-- Score bij een uitdaging invullen; de uitdaging is klaar zodra beide spelers gespeeld hebben
create or replace function public.submit_challenge_score(p_challenge uuid, p_score integer) returns challenges
language plpgsql security definer set search_path = public as $$
declare c challenges;
begin
  if p_score < 0 or p_score > 99999 then raise exception 'bad_score'; end if;
  update challenges set
    challenger_score = case when challenger = auth.uid() and challenger_score is null then p_score else challenger_score end,
    opponent_score   = case when opponent   = auth.uid() and opponent_score   is null then p_score else opponent_score end
  where id = p_challenge and status = 'open' and (challenger = auth.uid() or opponent = auth.uid())
  returning * into c;
  if c.id is null then raise exception 'challenge_not_open'; end if;
  if c.challenger_score is not null and c.opponent_score is not null then
    update challenges set status = 'done' where id = c.id returning * into c;
  end if;
  return c;
end;
$$;

create or replace function public.decline_challenge(p_challenge uuid) returns void
language sql security definer set search_path = public as $$
  update challenges set status = 'declined'
  where id = p_challenge and opponent = auth.uid() and status = 'open';
$$;

-- Account en alle gegevens verwijderen (de profielfoto wist de app vooraf zelf)
create or replace function public.delete_my_account() returns void
language plpgsql security definer set search_path = public, auth as $$
begin
  if auth.uid() is null then raise exception 'not_logged_in'; end if;
  delete from groups g where g.created_by = auth.uid()
    and not exists (select 1 from group_members m where m.group_id = g.id and m.user_id <> auth.uid());
  delete from auth.users where id = auth.uid();
end;
$$;

-- ---------- Wie mag wat (Row Level Security) ----------

alter table public.profiles      enable row level security;
alter table public.device_stats  enable row level security;
alter table public.friendships   enable row level security;
alter table public.groups        enable row level security;
alter table public.group_members enable row level security;
alter table public.scores        enable row level security;
alter table public.challenges    enable row level security;

drop policy if exists profiles_read   on public.profiles;
drop policy if exists profiles_update on public.profiles;
create policy profiles_read   on public.profiles for select to authenticated using (public.can_see(id));
create policy profiles_update on public.profiles for update to authenticated using (id = auth.uid()) with check (id = auth.uid());

drop policy if exists stats_read  on public.device_stats;
drop policy if exists stats_write on public.device_stats;
drop policy if exists stats_change on public.device_stats;
drop policy if exists stats_delete on public.device_stats;
create policy stats_read   on public.device_stats for select to authenticated using (public.can_see(user_id));
create policy stats_write  on public.device_stats for insert to authenticated with check (user_id = auth.uid());
create policy stats_change on public.device_stats for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy stats_delete on public.device_stats for delete to authenticated using (user_id = auth.uid());

drop policy if exists friends_read on public.friendships;
create policy friends_read on public.friendships for select to authenticated using (requester = auth.uid() or addressee = auth.uid());

drop policy if exists groups_read  on public.groups;
drop policy if exists members_read on public.group_members;
create policy groups_read  on public.groups        for select to authenticated using (public.is_member(id));
create policy members_read on public.group_members for select to authenticated using (public.is_member(group_id));

drop policy if exists scores_read   on public.scores;
drop policy if exists scores_insert on public.scores;
drop policy if exists scores_delete on public.scores;
create policy scores_read   on public.scores for select to authenticated using (public.can_see(user_id));
create policy scores_insert on public.scores for insert to authenticated with check (user_id = auth.uid());
create policy scores_delete on public.scores for delete to authenticated using (user_id = auth.uid());

drop policy if exists challenges_read   on public.challenges;
drop policy if exists challenges_insert on public.challenges;
create policy challenges_read   on public.challenges for select to authenticated using (challenger = auth.uid() or opponent = auth.uid());
create policy challenges_insert on public.challenges for insert to authenticated
  with check (challenger = auth.uid() and public.are_friends(auth.uid(), opponent) and challenger_score is null and opponent_score is null and status = 'open');

-- Niet-ingelogde bezoekers mogen niets
revoke all on public.profiles, public.device_stats, public.friendships, public.groups, public.group_members, public.scores, public.challenges from anon;
grant select, update on public.profiles to authenticated;
grant select, insert, update, delete on public.device_stats to authenticated;
grant select on public.friendships, public.groups, public.group_members to authenticated;
grant select, insert, delete on public.scores to authenticated;
grant select, insert on public.challenges to authenticated;

revoke execute on function public.add_friend(text), public.accept_friend(uuid), public.remove_friend(uuid),
  public.create_group(text), public.join_group(text), public.leave_group(uuid),
  public.submit_challenge_score(uuid, integer), public.decline_challenge(uuid), public.delete_my_account() from anon, public;
grant execute on function public.add_friend(text), public.accept_friend(uuid), public.remove_friend(uuid),
  public.create_group(text), public.join_group(text), public.leave_group(uuid),
  public.submit_challenge_score(uuid, integer), public.decline_challenge(uuid), public.delete_my_account() to authenticated;

-- ---------- Profielfoto's: verwijderd (versie 49) ----------
-- De profielafbeelding is nu het 3D-karakter. De opslag van foto's wordt niet meer gebruikt.
drop policy if exists avatars_read   on storage.objects;
drop policy if exists avatars_insert on storage.objects;
drop policy if exists avatars_update on storage.objects;
drop policy if exists avatars_delete on storage.objects;
update public.profiles set avatar_url = null where avatar_url is not null;
-- Verwijder daarna in het dashboard (Storage) de bucket 'avatars' met de oude foto's.

-- =====================================================================
--  VERSIE 49: OVERZICHT, BEHEERDER EN ONLINE UITNODIGINGEN
--  Veilig om opnieuw uit te voeren.
-- =====================================================================

-- ---------- 1. Leesbare kolommen in profiles ----------
-- De app bewaart alles in de kolom settings (JSON). Een trigger zet daaruit de belangrijkste
-- gegevens in gewone kolommen, zodat je in het dashboard in één oogopslag ziet wie wat draagt en welke rang iedereen heeft.
alter table public.profiles add column if not exists username text;
alter table public.profiles add column if not exists is_admin boolean not null default false;
alter table public.profiles add column if not exists points integer not null default 0;
alter table public.profiles add column if not exists title text;
alter table public.profiles add column if not exists division_padel integer not null default 0;
alter table public.profiles add column if not exists division_tennis integer not null default 0;
alter table public.profiles add column if not exists division_pickleball integer not null default 0;
alter table public.profiles add column if not exists rank_points_padel integer not null default 0;
alter table public.profiles add column if not exists rank_points_tennis integer not null default 0;
alter table public.profiles add column if not exists rank_points_pickleball integer not null default 0;
alter table public.profiles add column if not exists gender text;
alter table public.profiles add column if not exists skin text;
alter table public.profiles add column if not exists hair text;
alter table public.profiles add column if not exists beard text;
alter table public.profiles add column if not exists hair_color text;
alter table public.profiles add column if not exists shirt text;
alter table public.profiles add column if not exists shorts text;
alter table public.profiles add column if not exists shoes text;
alter table public.profiles add column if not exists extra text;
alter table public.profiles add column if not exists racket jsonb;
alter table public.profiles add column if not exists avatar jsonb;
alter table public.profiles add column if not exists unlocked text[] not null default '{}';
alter table public.profiles add column if not exists updated_at timestamptz not null default now();
create index if not exists profiles_username_idx on public.profiles (lower(username));

-- ---------- 2. Beheerder ----------
create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select is_admin from public.profiles where id = auth.uid()), false);
$$;

-- divisienamen (0 = Brons ... 6 = Legende)
create or replace function public.division_name(d integer) returns text language sql immutable as $$
  select (array['Brons','Zilver','Goud','Platina','Diamant','Pro','Legende'])[least(greatest(coalesce(d,0),0),6) + 1];
$$;

-- ---------- 3. Trigger: kolommen <-> settings ----------
create or replace function public.profiles_sync() returns trigger
language plpgsql security definer set search_path = public as $$
declare s jsonb; a jsonb; from_app boolean;
begin
  -- niemand maakt zichzelf beheerder (behalve via de SQL-editor of als bestaande beheerder)
  if tg_op = 'UPDATE' and new.is_admin is distinct from old.is_admin and auth.uid() is not null and not public.is_admin() then
    new.is_admin := old.is_admin;
  end if;
  from_app := tg_op = 'INSERT' or new.settings is distinct from old.settings;
  if from_app then
    s := coalesce(new.settings, '{}'::jsonb); a := s -> 'avatar';
    new.username   := coalesce(nullif(new.display_name, ''), new.username);
    new.points     := coalesce((s ->> 'points')::numeric::int, new.points, 0);
    new.title      := coalesce(s ->> 'title', new.title);
    new.division_padel        := coalesce((s #>> '{career,padel,div}')::int, new.division_padel, 0);
    new.division_tennis       := coalesce((s #>> '{career,tennis,div}')::int, new.division_tennis, 0);
    new.division_pickleball   := coalesce((s #>> '{career,pickleball,div}')::int, new.division_pickleball, 0);
    new.rank_points_padel     := coalesce((s #>> '{career,padel,pts}')::numeric::int, new.rank_points_padel, 0);
    new.rank_points_tennis    := coalesce((s #>> '{career,tennis,pts}')::numeric::int, new.rank_points_tennis, 0);
    new.rank_points_pickleball:= coalesce((s #>> '{career,pickleball,pts}')::numeric::int, new.rank_points_pickleball, 0);
    if a is not null then
      new.avatar := a; new.gender := a ->> 'gender'; new.skin := a ->> 'skin'; new.hair := a ->> 'hair'; new.beard := a ->> 'beard';
      new.hair_color := a ->> 'hairCol'; new.shirt := a ->> 'shirt'; new.shorts := a ->> 'shorts'; new.shoes := a ->> 'shoes'; new.extra := a ->> 'extra'; new.racket := a -> 'racket';
    end if;
    if jsonb_typeof(s -> 'owned') = 'array' then new.unlocked := array(select jsonb_array_elements_text(s -> 'owned')); end if;
  else
    -- de beheerder paste kolommen aan: terugschrijven naar settings, zodat de app het overneemt
    s := coalesce(new.settings, '{}'::jsonb);
    s := jsonb_set(s, '{points}', to_jsonb(new.points));
    if new.title is not null then s := jsonb_set(s, '{title}', to_jsonb(new.title)); end if;
    s := jsonb_set(s, '{career}', coalesce(s -> 'career', '{}'::jsonb));
    s := jsonb_set(s, '{career,padel}', coalesce(s #> '{career,padel}', '{}'::jsonb) || jsonb_build_object('div', new.division_padel, 'pts', new.rank_points_padel));
    s := jsonb_set(s, '{career,tennis}', coalesce(s #> '{career,tennis}', '{}'::jsonb) || jsonb_build_object('div', new.division_tennis, 'pts', new.rank_points_tennis));
    s := jsonb_set(s, '{career,pickleball}', coalesce(s #> '{career,pickleball}', '{}'::jsonb) || jsonb_build_object('div', new.division_pickleball, 'pts', new.rank_points_pickleball));
    s := jsonb_set(s, '{owned}', to_jsonb(coalesce(new.unlocked, '{}')));
    if new.shirt is not null then
      s := jsonb_set(s, '{avatar}', coalesce(s -> 'avatar', '{}'::jsonb) || jsonb_strip_nulls(jsonb_build_object('gender', new.gender, 'skin', new.skin, 'hair', new.hair, 'beard', new.beard,
        'hairCol', new.hair_color, 'shirt', new.shirt, 'shorts', new.shorts, 'shoes', new.shoes, 'extra', new.extra)));
    end if;
    new.settings := s; new.settings_updated_at := now();
    new.username := coalesce(nullif(new.display_name, ''), new.username);
  end if;
  new.updated_at := now();
  return new;
end $$;
drop trigger if exists profiles_sync on public.profiles;
create trigger profiles_sync before insert or update on public.profiles for each row execute function public.profiles_sync();
update public.profiles set settings = settings;   -- kolommen meteen vullen voor bestaande accounts

-- ---------- 4. Beveiliging: de beheerder ziet en wijzigt alles ----------
drop policy if exists profiles_admin_read on public.profiles;
drop policy if exists profiles_admin_update on public.profiles;
create policy profiles_admin_read   on public.profiles for select to authenticated using (public.is_admin());
create policy profiles_admin_update on public.profiles for update to authenticated using (public.is_admin()) with check (public.is_admin());
drop policy if exists stats_admin_read on public.device_stats;       create policy stats_admin_read on public.device_stats for select to authenticated using (public.is_admin());
drop policy if exists friends_admin_read on public.friendships;      create policy friends_admin_read on public.friendships for select to authenticated using (public.is_admin());
drop policy if exists groups_admin_read on public.groups;            create policy groups_admin_read on public.groups for select to authenticated using (public.is_admin());
drop policy if exists members_admin_read on public.group_members;    create policy members_admin_read on public.group_members for select to authenticated using (public.is_admin());
drop policy if exists scores_admin_read on public.scores;            create policy scores_admin_read on public.scores for select to authenticated using (public.is_admin());
drop policy if exists challenges_admin_read on public.challenges;    create policy challenges_admin_read on public.challenges for select to authenticated using (public.is_admin());

-- ---------- 5. Online uitnodigingen ----------
create table if not exists public.invites (
  id uuid primary key default gen_random_uuid(),
  from_user uuid not null references public.profiles(id) on delete cascade,
  to_user uuid not null references public.profiles(id) on delete cascade,
  code text not null check (code ~ '^[0-9]{4}$'),
  sport text,
  created_at timestamptz not null default now()
);
alter table public.invites enable row level security;
drop policy if exists invites_read on public.invites;
drop policy if exists invites_insert on public.invites;
drop policy if exists invites_delete on public.invites;
create policy invites_read   on public.invites for select to authenticated using (from_user = auth.uid() or to_user = auth.uid() or public.is_admin());
create policy invites_insert on public.invites for insert to authenticated with check (from_user = auth.uid() and public.are_friends(from_user, to_user));
create policy invites_delete on public.invites for delete to authenticated using (from_user = auth.uid() or to_user = auth.uid());

-- ---------- 6. Spelersoverzicht: een gewone tabel die je in het dashboard kunt aanpassen ----------
-- Elke wijziging in de app komt hier vanzelf in. Pas je hier iets aan (punten, divisie, kleding, ...),
-- dan gaat dat naar profiles en van daaruit naar de app van die speler.
do $$ begin
  if exists (select 1 from pg_class c join pg_namespace n on n.oid = c.relnamespace where n.nspname = 'public' and c.relname = 'spelers_overzicht' and c.relkind = 'v') then
    execute 'drop view public.spelers_overzicht';
  end if;
end $$;
create table if not exists public.spelers_overzicht (
  id uuid primary key references public.profiles(id) on delete cascade,
  speler text, punten integer, titel text,
  divisie_padel text, divisie_tennis text, divisie_pickleball text,
  ranking_padel integer, ranking_tennis integer, ranking_pickleball integer,
  geslacht text, kapsel text, baard text, haarkleur text, shirt text, broek text, schoenen text, extra text,
  racket jsonb, vrijgespeeld text[], beheerder boolean not null default false, laatst_gewijzigd timestamptz
);
create or replace function public.division_index(t text) returns integer language sql immutable as $$
  select coalesce(array_position(array['brons','zilver','goud','platina','diamant','pro','legende'], lower(trim(coalesce(t, 'brons')))) - 1, 0);
$$;
-- van profiles naar het overzicht
create or replace function public.overzicht_from_profile() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into public.spelers_overzicht as o (id, speler, punten, titel, divisie_padel, divisie_tennis, divisie_pickleball, ranking_padel, ranking_tennis, ranking_pickleball,
    geslacht, kapsel, baard, haarkleur, shirt, broek, schoenen, extra, racket, vrijgespeeld, beheerder, laatst_gewijzigd)
  values (new.id, new.username, new.points, new.title, public.division_name(new.division_padel), public.division_name(new.division_tennis), public.division_name(new.division_pickleball),
    new.rank_points_padel, new.rank_points_tennis, new.rank_points_pickleball, new.gender, new.hair, new.beard, new.hair_color, new.shirt, new.shorts, new.shoes, new.extra,
    new.racket, new.unlocked, new.is_admin, new.updated_at)
  on conflict (id) do update set speler = excluded.speler, punten = excluded.punten, titel = excluded.titel, divisie_padel = excluded.divisie_padel, divisie_tennis = excluded.divisie_tennis,
    divisie_pickleball = excluded.divisie_pickleball, ranking_padel = excluded.ranking_padel, ranking_tennis = excluded.ranking_tennis, ranking_pickleball = excluded.ranking_pickleball,
    geslacht = excluded.geslacht, kapsel = excluded.kapsel, baard = excluded.baard, haarkleur = excluded.haarkleur, shirt = excluded.shirt, broek = excluded.broek, schoenen = excluded.schoenen,
    extra = excluded.extra, racket = excluded.racket, vrijgespeeld = excluded.vrijgespeeld, beheerder = excluded.beheerder, laatst_gewijzigd = excluded.laatst_gewijzigd;
  return new;
end $$;
drop trigger if exists overzicht_sync on public.profiles;
create trigger overzicht_sync after insert or update on public.profiles for each row execute function public.overzicht_from_profile();
-- van het overzicht naar profiles (alleen bij een rechtstreekse aanpassing in het overzicht)
create or replace function public.overzicht_to_profile() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if pg_trigger_depth() > 1 then return new; end if;
  update public.profiles set
    display_name = coalesce(nullif(new.speler, ''), display_name), points = coalesce(new.punten, points), title = new.titel,
    division_padel = public.division_index(new.divisie_padel), division_tennis = public.division_index(new.divisie_tennis), division_pickleball = public.division_index(new.divisie_pickleball),
    rank_points_padel = coalesce(new.ranking_padel, rank_points_padel), rank_points_tennis = coalesce(new.ranking_tennis, rank_points_tennis), rank_points_pickleball = coalesce(new.ranking_pickleball, rank_points_pickleball),
    gender = new.geslacht, hair = new.kapsel, beard = new.baard, hair_color = new.haarkleur, shirt = new.shirt, shorts = new.broek, shoes = new.schoenen, extra = new.extra,
    unlocked = coalesce(new.vrijgespeeld, '{}'), is_admin = new.beheerder
  where id = new.id;
  return new;
end $$;
drop trigger if exists overzicht_edit on public.spelers_overzicht;
create trigger overzicht_edit after update on public.spelers_overzicht for each row execute function public.overzicht_to_profile();
alter table public.spelers_overzicht enable row level security;
drop policy if exists overzicht_admin_read on public.spelers_overzicht;
drop policy if exists overzicht_admin_update on public.spelers_overzicht;
create policy overzicht_admin_read   on public.spelers_overzicht for select to authenticated using (public.is_admin());
create policy overzicht_admin_update on public.spelers_overzicht for update to authenticated using (public.is_admin()) with check (public.is_admin());
update public.profiles set updated_at = updated_at;   -- het overzicht meteen vullen voor bestaande accounts

-- =====================================================================
--  VERSIE 53: ANTI-CHEAT, SWINGPOINTS, WINKEL, PROFIELFOTO'S, ONLINE KAMERS
--  Veilig om opnieuw uit te voeren.
-- =====================================================================

-- ---------- A. Nieuwe kolommen ----------
alter table public.profiles add column if not exists first_name text;
alter table public.profiles add column if not exists last_name text;
alter table public.profiles add column if not exists coins integer not null default 0;            -- winkelpunten
alter table public.profiles add column if not exists swing_points integer not null default 0;     -- SwingPoints (ranking)
alter table public.profiles add column if not exists division text not null default 'Brons';
alter table public.profiles add column if not exists equipped_gear jsonb;                        -- wat de speler draagt (kleding, racket)
alter table public.profiles add column if not exists unlocked_items text[] not null default '{}';
alter table public.profiles add column if not exists avatar_version integer not null default 0;
alter table public.profiles add column if not exists last_award_at timestamptz;
update public.profiles set coins = greatest(coins, coalesce(points, 0)), unlocked_items = case when cardinality(unlocked_items) = 0 then coalesce(unlocked, '{}') else unlocked_items end;

-- ---------- B. Divisies op basis van SwingPoints ----------
create or replace function public.division_for(sp integer) returns text language sql immutable as $$
  select case when sp >= 3500 then 'Legende' when sp >= 2500 then 'Pro' when sp >= 1800 then 'Diamant' when sp >= 1200 then 'Platina'
              when sp >= 700 then 'Goud' when sp >= 300 then 'Zilver' else 'Brons' end;
$$;
create or replace function public.title_for(d text) returns text language sql immutable as $$
  select case d when 'Legende' then 'SwingLab Legende' when 'Pro' then 'Pro Tour' when 'Diamant' then 'All-Star' when 'Platina' then 'Master'
                when 'Goud' then 'Competitiespeler' when 'Zilver' then 'Clubspeler' else 'Rookie' end;
$$;

-- ---------- C. Bewaking: spelers kunnen beschermde velden niet zelf aanpassen ----------
-- Toegelaten voor een speler zelf: naam, voornaam, achternaam, avatar_version, equipped_gear, settings (zonder punten).
-- Coins, swing_points, division, unlocked_items, titel en is_admin veranderen alleen via de veilige functies hieronder,
-- door de beheerder, of in het Supabase-dashboard.
create or replace function public.profiles_guard() returns trigger
language plpgsql security definer set search_path = public as $$
declare a jsonb;
begin
  if tg_op = 'UPDATE' and auth.uid() is not null and not public.is_admin() and coalesce(current_setting('swinglab.rpc', true), '') <> '1' then
    new.coins := old.coins; new.swing_points := old.swing_points; new.division := old.division; new.unlocked_items := old.unlocked_items;
    new.is_admin := old.is_admin; new.title := old.title; new.points := old.points; new.unlocked := old.unlocked;
    new.division_padel := old.division_padel; new.division_tennis := old.division_tennis; new.division_pickleball := old.division_pickleball;
    new.rank_points_padel := old.rank_points_padel; new.rank_points_tennis := old.rank_points_tennis; new.rank_points_pickleball := old.rank_points_pickleball;
    new.last_award_at := old.last_award_at;
  end if;
  -- wat de speler draagt komt uit de app (veilig om zelf te kiezen)
  a := new.settings -> 'avatar';
  if a is not null and (tg_op = 'INSERT' or new.settings is distinct from old.settings) then
    new.equipped_gear := a; new.avatar := a; new.gender := a ->> 'gender'; new.skin := a ->> 'skin'; new.hair := a ->> 'hair'; new.beard := a ->> 'beard';
    new.hair_color := a ->> 'hairCol'; new.shirt := a ->> 'shirt'; new.shorts := a ->> 'shorts'; new.shoes := a ->> 'shoes'; new.extra := a ->> 'extra'; new.racket := a -> 'racket';
  end if;
  new.username := coalesce(nullif(trim(coalesce(new.first_name, '') || ' ' || coalesce(new.last_name, '')), ''), nullif(new.display_name, ''), new.username);
  new.points := new.coins; new.unlocked := new.unlocked_items;
  new.division := public.division_for(new.swing_points);
  new.updated_at := now();
  return new;
end $$;
drop trigger if exists profiles_sync on public.profiles;
drop trigger if exists profiles_guard on public.profiles;
create trigger profiles_guard before insert or update on public.profiles for each row execute function public.profiles_guard();

-- ---------- D. Veilige functies (RPC) ----------
-- Na een training of wedstrijd: winkelpunten (coins) en SwingPoints toekennen, met de juiste divisie.
create or replace function public.award_match(p_mode text, p_good integer default 0, p_won boolean default false, p_stronger boolean default false)
returns json language plpgsql security definer set search_path = public as $$
declare me public.profiles; c integer := 0; sp integer := 0; before_div text; good integer := least(greatest(coalesce(p_good, 0), 0), 300);
begin
  if auth.uid() is null then raise exception 'Niet ingelogd'; end if;
  select * into me from public.profiles where id = auth.uid() for update;
  if me.last_award_at is not null and me.last_award_at > now() - interval '10 seconds' then raise exception 'Te snel na elkaar'; end if;
  before_div := public.division_for(me.swing_points);
  if p_mode = 'ranked' then sp := case when p_won then (case when p_stronger then 30 else 25 end) else -12 end;     -- ranking: alleen SwingPoints
  elsif p_mode = 'match' then c := good * 10 + case when p_won then 500 else 150 end;                              -- wedstrijd: winkelpunten
  else c := good * 10; end if;                                                                                     -- training: winkelpunten
  perform set_config('swinglab.rpc', '1', true);
  update public.profiles set coins = coins + c, swing_points = greatest(0, swing_points + sp), last_award_at = now() where id = auth.uid() returning * into me;
  -- exclusieve items en titels voor elke bereikte divisie
  update public.profiles set
    unlocked_items = (select array(select distinct unnest(me.unlocked_items || (select array_agg('div:' || lower(d)) from unnest(array['Brons','Zilver','Goud','Platina','Diamant','Pro','Legende']) with ordinality t(d, n)
                       where n <= array_position(array['Brons','Zilver','Goud','Platina','Diamant','Pro','Legende'], public.division_for(me.swing_points)))))),
    title = public.title_for(public.division_for(me.swing_points))
  where id = auth.uid() returning * into me;
  return json_build_object('coins', me.coins, 'swing_points', me.swing_points, 'division', me.division, 'title', me.title, 'unlocked_items', me.unlocked_items,
    'promoted', me.division <> before_div and me.swing_points > 0 and sp > 0, 'demoted', me.division <> before_div and sp < 0, 'coins_added', c, 'sp_added', sp);
end $$;

-- De winkel: prijzen staan op de server, niet in de browser.
create table if not exists public.shop_items (id text primary key, price integer not null check (price >= 0));
insert into public.shop_items (id, price) values
  ('hair:kort', 3000),
  ('hair:buzz', 3000),
  ('hair:afro', 6000),
  ('hair:hanenkam', 15000),
  ('hair:cornrows', 8000),
  ('hair:bob', 3000),
  ('hair:lang', 5000),
  ('hair:vlecht', 6000),
  ('hair:boxbraids', 12000),
  ('beard:sik', 4000),
  ('beard:kort', 6000),
  ('beard:vol', 9000),
  ('shirt:navy', 2000),
  ('shirt:rood', 2000),
  ('shirt:groen', 2000),
  ('shirt:oranje', 2000),
  ('shirt:roze', 3000),
  ('shirt:paars', 3000),
  ('shirt:streep', 8000),
  ('shirt:hoepels', 8000),
  ('shirt:ruit', 10000),
  ('shirt:stippen', 10000),
  ('shirt:diagonaal', 12000),
  ('shirt:pro', 20000),
  ('shirt:camo', 30000),
  ('shirt:goud', 60000),
  ('shirt:regenboog', 80000),
  ('shorts:grijs', 1500),
  ('shorts:blauw', 2000),
  ('shorts:groen', 2000),
  ('shorts:oranje', 3000),
  ('shorts:rood', 6000),
  ('shorts:camo', 25000),
  ('shoes:rood', 4000),
  ('shoes:blauw', 4000),
  ('shoes:neon', 15000),
  ('shoes:goud', 50000),
  ('extra:zweetband', 6000),
  ('extra:pet', 10000),
  ('extra:bril', 5000),
  ('extra:zonnebril', 20000),
  ('extra:oorbellen', 4000),
  ('rkshape:padel:traan', 4000),
  ('rkshape:padel:diamant', 8000),
  ('rkshape:tennis:oversize', 4000),
  ('rkshape:tennis:compact', 4000),
  ('rkshape:pickleball:lang', 4000),
  ('rkshape:pickleball:breed', 4000),
  ('rkcol:roze', 1500),
  ('rkcol:paars', 1500),
  ('rkcol:navy', 1500),
  ('rkcol:neon', 6000)
on conflict (id) do update set price = excluded.price;
alter table public.shop_items enable row level security;
drop policy if exists shop_read on public.shop_items;
create policy shop_read on public.shop_items for select to anon, authenticated using (true);

create or replace function public.buy_item(p_item text)
returns json language plpgsql security definer set search_path = public as $$
declare pr integer; me public.profiles;
begin
  if auth.uid() is null then raise exception 'Niet ingelogd'; end if;
  select price into pr from public.shop_items where id = p_item;
  if pr is null then raise exception 'Onbekend item'; end if;
  select * into me from public.profiles where id = auth.uid() for update;
  if p_item = any(me.unlocked_items) then return json_build_object('coins', me.coins, 'unlocked_items', me.unlocked_items, 'already', true); end if;
  if me.coins < pr then raise exception 'Niet genoeg punten'; end if;
  perform set_config('swinglab.rpc', '1', true);
  update public.profiles set coins = coins - pr, unlocked_items = array_append(unlocked_items, p_item) where id = auth.uid() returning * into me;
  return json_build_object('coins', me.coins, 'unlocked_items', me.unlocked_items);
end $$;

-- Beheerder: alles van elk account aanpassen (ook via het verborgen paneel in de app)
create or replace function public.admin_update_profile(p_id uuid, p jsonb)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Alleen voor de beheerder'; end if;
  perform set_config('swinglab.rpc', '1', true);
  update public.profiles set
    first_name = coalesce(p ->> 'first_name', first_name), last_name = coalesce(p ->> 'last_name', last_name), display_name = coalesce(p ->> 'display_name', display_name),
    coins = coalesce((p ->> 'coins')::int, coins), swing_points = coalesce((p ->> 'swing_points')::int, swing_points),
    unlocked_items = coalesce(array(select jsonb_array_elements_text(p -> 'unlocked_items')), unlocked_items), is_admin = coalesce((p ->> 'is_admin')::boolean, is_admin)
  where id = p_id;
end $$;
create or replace function public.admin_delete_profile(p_id uuid) returns void language plpgsql security definer set search_path = public, auth as $$
begin
  if not public.is_admin() then raise exception 'Alleen voor de beheerder'; end if;
  delete from auth.users where id = p_id;
end $$;
-- Je eigen account verwijderen (de app wist eerst je profielfoto uit de opslag)
create or replace function public.delete_my_account() returns void language plpgsql security definer set search_path = public, auth as $$
begin
  if auth.uid() is null then raise exception 'Niet ingelogd'; end if;
  delete from auth.users where id = auth.uid();
end $$;
revoke all on function public.award_match(text, integer, boolean, boolean) from public, anon;
revoke all on function public.buy_item(text) from public, anon;
revoke all on function public.delete_my_account() from public, anon;
revoke all on function public.admin_update_profile(uuid, jsonb) from public, anon;
revoke all on function public.admin_delete_profile(uuid) from public, anon;
grant execute on function public.award_match(text, integer, boolean, boolean) to authenticated;
grant execute on function public.buy_item(text) to authenticated;
grant execute on function public.delete_my_account() to authenticated;
grant execute on function public.admin_update_profile(uuid, jsonb) to authenticated;
grant execute on function public.admin_delete_profile(uuid) to authenticated;
drop policy if exists profiles_admin_delete on public.profiles;
create policy profiles_admin_delete on public.profiles for delete to authenticated using (public.is_admin());

-- ---------- E. Ranglijst: alleen echte spelers ----------
create or replace view public.ranglijst with (security_invoker = true) as
select id, username, swing_points, division, title, avatar_version, rank() over (order by swing_points desc) as plaats
from public.profiles where coalesce(username, '') <> '' order by swing_points desc;

-- ---------- F. Online kamers ----------
create table if not exists public.rooms (
  code text primary key check (code ~ '^[0-9]{4}$'),
  host uuid not null references public.profiles(id) on delete cascade,
  sport text, open boolean not null default true, created_at timestamptz not null default now()
);
alter table public.rooms enable row level security;
drop policy if exists rooms_read on public.rooms; drop policy if exists rooms_write on public.rooms; drop policy if exists rooms_admin on public.rooms;
create policy rooms_read  on public.rooms for select to authenticated using (true);
create policy rooms_write on public.rooms for all to authenticated using (host = auth.uid()) with check (host = auth.uid());
create policy rooms_admin on public.rooms for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- ---------- G. Profielfoto's: kleine bestanden, één per speler ----------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('avatars', 'avatars', true, 102400, array['image/jpeg', 'image/webp', 'image/png'])
on conflict (id) do update set public = true, file_size_limit = 102400, allowed_mime_types = array['image/jpeg', 'image/webp', 'image/png'];
drop policy if exists avatars_read on storage.objects;
drop policy if exists avatars_insert on storage.objects;
drop policy if exists avatars_update on storage.objects;
drop policy if exists avatars_delete on storage.objects;
create policy avatars_read   on storage.objects for select using (bucket_id = 'avatars');
create policy avatars_insert on storage.objects for insert to authenticated with check (bucket_id = 'avatars' and (storage.foldername(name))[1] = auth.uid()::text);
create policy avatars_update on storage.objects for update to authenticated using (bucket_id = 'avatars' and (storage.foldername(name))[1] = auth.uid()::text);
create policy avatars_delete on storage.objects for delete to authenticated using (bucket_id = 'avatars' and ((storage.foldername(name))[1] = auth.uid()::text or public.is_admin()));

-- ---------- H. Spelersoverzicht bijwerken met de nieuwe kolommen ----------
alter table public.spelers_overzicht add column if not exists coins integer;
alter table public.spelers_overzicht add column if not exists swing_points integer;
alter table public.spelers_overzicht add column if not exists divisie text;
create or replace function public.overzicht_from_profile() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into public.spelers_overzicht as o (id, speler, punten, coins, swing_points, divisie, titel, geslacht, kapsel, baard, haarkleur, shirt, broek, schoenen, extra, racket, vrijgespeeld, beheerder, laatst_gewijzigd)
  values (new.id, new.username, new.coins, new.coins, new.swing_points, new.division, new.title, new.gender, new.hair, new.beard, new.hair_color, new.shirt, new.shorts, new.shoes, new.extra, new.racket, new.unlocked_items, new.is_admin, new.updated_at)
  on conflict (id) do update set speler = excluded.speler, punten = excluded.punten, coins = excluded.coins, swing_points = excluded.swing_points, divisie = excluded.divisie, titel = excluded.titel,
    geslacht = excluded.geslacht, kapsel = excluded.kapsel, baard = excluded.baard, haarkleur = excluded.haarkleur, shirt = excluded.shirt, broek = excluded.broek, schoenen = excluded.schoenen,
    extra = excluded.extra, racket = excluded.racket, vrijgespeeld = excluded.vrijgespeeld, beheerder = excluded.beheerder, laatst_gewijzigd = excluded.laatst_gewijzigd;
  return new;
end $$;
create or replace function public.overzicht_to_profile() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if pg_trigger_depth() > 1 then return new; end if;
  perform set_config('swinglab.rpc', '1', true);
  update public.profiles set display_name = coalesce(nullif(new.speler, ''), display_name), coins = coalesce(new.coins, new.punten, coins), swing_points = coalesce(new.swing_points, swing_points),
    title = new.titel, gender = new.geslacht, hair = new.kapsel, beard = new.baard, hair_color = new.haarkleur, shirt = new.shirt, shorts = new.broek, shoes = new.schoenen, extra = new.extra,
    unlocked_items = coalesce(new.vrijgespeeld, '{}'), is_admin = new.beheerder
  where id = new.id;
  return new;
end $$;
update public.profiles set updated_at = now();

-- =====================================================================
--  VERSIE 61: AANPASSEN IN HET DASHBOARD WERKT OOK VIA DE OUDE KOLOMMEN
-- =====================================================================
create or replace function public.division_start(d text) returns integer language sql immutable as $$
  select case lower(trim(coalesce(d, ''))) when 'legende' then 3500 when 'pro' then 2500 when 'diamant' then 1800 when 'platina' then 1200
    when 'goud' then 700 when 'zilver' then 300 when 'brons' then 0 else null end;
$$;
create or replace function public.profiles_guard() returns trigger
language plpgsql security definer set search_path = public as $$
declare a jsonb; dash boolean := auth.uid() is null;
begin
  if tg_op = 'UPDATE' and not dash and not public.is_admin() and coalesce(current_setting('swinglab.rpc', true), '') <> '1' then
    new.coins := old.coins; new.swing_points := old.swing_points; new.division := old.division; new.unlocked_items := old.unlocked_items;
    new.is_admin := old.is_admin; new.title := old.title; new.points := old.points; new.unlocked := old.unlocked;
    new.division_padel := old.division_padel; new.division_tennis := old.division_tennis; new.division_pickleball := old.division_pickleball;
    new.rank_points_padel := old.rank_points_padel; new.rank_points_tennis := old.rank_points_tennis; new.rank_points_pickleball := old.rank_points_pickleball;
    new.last_award_at := old.last_award_at;
  end if;
  -- in het dashboard of de SQL-editor: een aanpassing in een oude kolom gaat naar de echte kolom
  if tg_op = 'UPDATE' and (dash or public.is_admin()) then
    if new.points is distinct from old.points and new.coins is not distinct from old.coins then new.coins := coalesce(new.points, 0); end if;
    if new.unlocked is distinct from old.unlocked and new.unlocked_items is not distinct from old.unlocked_items then new.unlocked_items := coalesce(new.unlocked, '{}'); end if;
    if new.division is distinct from old.division and new.swing_points is not distinct from old.swing_points and public.division_start(new.division) is not null then
      new.swing_points := public.division_start(new.division); new.title := public.title_for(public.division_for(new.swing_points));
    end if;
  end if;
  a := new.settings -> 'avatar';
  if a is not null and (tg_op = 'INSERT' or new.settings is distinct from old.settings) then
    new.equipped_gear := a; new.avatar := a; new.gender := a ->> 'gender'; new.skin := a ->> 'skin'; new.hair := a ->> 'hair'; new.beard := a ->> 'beard';
    new.hair_color := a ->> 'hairCol'; new.shirt := a ->> 'shirt'; new.shorts := a ->> 'shorts'; new.shoes := a ->> 'shoes'; new.extra := a ->> 'extra'; new.racket := a -> 'racket';
  end if;
  new.username := coalesce(nullif(trim(coalesce(new.first_name, '') || ' ' || coalesce(new.last_name, '')), ''), nullif(new.display_name, ''), new.username);
  new.points := new.coins; new.unlocked := new.unlocked_items;
  new.division := public.division_for(new.swing_points);
  if tg_op = 'UPDATE' and new.swing_points is distinct from old.swing_points then new.title := public.title_for(new.division); end if;
  new.updated_at := now();
  return new;
end $$;
create or replace function public.overzicht_to_profile() returns trigger
language plpgsql security definer set search_path = public as $$
declare c integer; sp integer;
begin
  if pg_trigger_depth() > 1 then return new; end if;
  c := case when new.coins is distinct from old.coins then new.coins when new.punten is distinct from old.punten then new.punten else null end;
  sp := case when new.swing_points is distinct from old.swing_points then new.swing_points when new.divisie is distinct from old.divisie then public.division_start(new.divisie) else null end;
  perform set_config('swinglab.rpc', '1', true);
  update public.profiles set display_name = coalesce(nullif(new.speler, ''), display_name), coins = coalesce(c, coins), swing_points = coalesce(sp, swing_points),
    title = case when new.titel is distinct from old.titel then new.titel else title end, gender = new.geslacht, hair = new.kapsel, beard = new.baard, hair_color = new.haarkleur, shirt = new.shirt, shorts = new.broek, shoes = new.schoenen, extra = new.extra,
    unlocked_items = coalesce(new.vrijgespeeld, '{}'), is_admin = new.beheerder
  where id = new.id;
  return new;
end $$;

-- ---------- 7. Jezelf beheerder maken (één keer, in de SQL-editor) ----------
-- Vervang 'Victor' door je eigen spelersnaam in de app:
-- update public.profiles set is_admin = true where username = 'Victor';
