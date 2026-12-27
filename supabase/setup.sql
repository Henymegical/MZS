-- МЗС. Установка в чистый проект Supabase, схема до v33 включительно.
-- Выполните весь файл одной командой в SQL Editor.
-- Файл собирается командой node scripts/generate-setup.js.
-- v7 уже включает изменения v5 и v6.
-- Для существующего проекта применяйте только пропущенные миграции по порядку.

BEGIN;

DO $setup$
BEGIN
  IF to_regclass('public.collections') IS NOT NULL
     OR to_regclass('public.restaurant_catalog') IS NOT NULL THEN
    RAISE EXCEPTION 'MZS is already installed. Apply pending migrations instead of setup.sql.';
  END IF;
END
$setup$;

-- schema.sql

-- НАШИ МАКИ — Supabase schema
-- Run the whole file once in Supabase SQL Editor.

create extension if not exists pgcrypto;

create table if not exists public.collections (
  id uuid primary key default gen_random_uuid(),
  name text not null default 'Наши Маки',
  invite_code text not null unique,
  created_by uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now()
);

create table if not exists public.members (
  collection_id uuid not null references public.collections(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  display_name text not null default 'Участник',
  role text not null default 'member' check (role in ('owner', 'member')),
  joined_at timestamptz not null default now(),
  primary key (collection_id, user_id)
);

create table if not exists public.restaurants (
  id uuid primary key default gen_random_uuid(),
  collection_id uuid not null references public.collections(id) on delete cascade,
  name text not null default 'Вкусно — и точка',
  city text not null,
  region text not null default '',
  address text not null default '',
  lat double precision,
  lng double precision,
  note text not null default '',
  osm_type text,
  osm_id bigint,
  added_by uuid not null references auth.users(id),
  created_at timestamptz not null default now(),
  constraint restaurants_lat_range check (lat is null or lat between -90 and 90),
  constraint restaurants_lng_range check (lng is null or lng between -180 and 180),
  constraint restaurants_coordinates_pair check ((lat is null and lng is null) or (lat is not null and lng is not null))
);

create table if not exists public.visits (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  visited_on date not null default current_date,
  note text not null default '',
  created_at timestamptz not null default now(),
  unique (restaurant_id, user_id)
);

alter table public.restaurants add column if not exists osm_type text;
alter table public.restaurants add column if not exists osm_id bigint;

create index if not exists restaurants_collection_idx on public.restaurants(collection_id);
create index if not exists restaurants_osm_idx on public.restaurants(collection_id, osm_type, osm_id);
create index if not exists visits_restaurant_idx on public.visits(restaurant_id);
create index if not exists visits_user_idx on public.visits(user_id);

-- SECURITY DEFINER avoids recursive RLS checks when membership is tested.
create or replace function public.is_collection_member(p_collection_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.members m
    where m.collection_id = p_collection_id and m.user_id = auth.uid()
  );
$$;

revoke all on function public.is_collection_member(uuid) from public;
grant execute on function public.is_collection_member(uuid) to authenticated;

create or replace function public.create_collection(p_name text, p_display_name text)
returns table(collection_id uuid, invite_code text)
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_collection_id uuid := gen_random_uuid();
  v_invite_code text;
  v_name text := coalesce(nullif(trim(p_name), ''), 'Наши Маки');
  v_display_name text := coalesce(nullif(trim(p_display_name), ''), 'Я');
begin
  if auth.uid() is null then raise exception 'Нужно войти в аккаунт'; end if;
  loop
    v_invite_code := upper(substr(encode(gen_random_bytes(6), 'hex'), 1, 8));
    exit when not exists (select 1 from public.collections c where c.invite_code = v_invite_code);
  end loop;
  insert into public.collections(id, name, invite_code, created_by)
    values (v_collection_id, v_name, v_invite_code, auth.uid());
  insert into public.members(collection_id, user_id, display_name, role)
    values (v_collection_id, auth.uid(), v_display_name, 'owner');
  return query select v_collection_id, v_invite_code;
end;
$$;

create or replace function public.join_collection(p_invite_code text, p_display_name text)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_collection_id uuid;
  v_display_name text := coalesce(nullif(trim(p_display_name), ''), 'Друг');
begin
  if auth.uid() is null then raise exception 'Нужно войти в аккаунт'; end if;
  select c.id into v_collection_id
    from public.collections c
    where upper(c.invite_code) = upper(trim(p_invite_code))
    for update;
  if v_collection_id is null then raise exception 'Код приглашения не найден'; end if;
  if not exists (select 1 from public.members m where m.collection_id = v_collection_id and m.user_id = auth.uid())
     and (select count(*) from public.members m where m.collection_id = v_collection_id) >= 2 then
    raise exception 'В этой коллекции уже два участника';
  end if;
  insert into public.members(collection_id, user_id, display_name, role)
    values (v_collection_id, auth.uid(), v_display_name, 'member')
    on conflict (collection_id, user_id) do update set display_name = excluded.display_name;
  return v_collection_id;
end;
$$;

revoke all on function public.create_collection(text, text) from public;
revoke all on function public.join_collection(text, text) from public;
grant execute on function public.create_collection(text, text) to authenticated;
grant execute on function public.join_collection(text, text) to authenticated;

alter table public.collections enable row level security;
alter table public.members enable row level security;
alter table public.restaurants enable row level security;
alter table public.visits enable row level security;

-- Collections: visible only to collection members.
drop policy if exists "members can read their collections" on public.collections;
create policy "members can read their collections" on public.collections
  for select to authenticated using (public.is_collection_member(id));

-- Members: users can see their group roster; users can see their own membership before joining.
drop policy if exists "members can read roster" on public.members;
create policy "members can read roster" on public.members
  for select to authenticated using (public.is_collection_member(collection_id) or user_id = auth.uid());

-- Restaurants: shared editing for every member of the collection.
drop policy if exists "members can read restaurants" on public.restaurants;
create policy "members can read restaurants" on public.restaurants
  for select to authenticated using (public.is_collection_member(collection_id));
drop policy if exists "members can add restaurants" on public.restaurants;
create policy "members can add restaurants" on public.restaurants
  for insert to authenticated with check (public.is_collection_member(collection_id) and added_by = auth.uid());
drop policy if exists "members can edit restaurants" on public.restaurants;
create policy "members can edit restaurants" on public.restaurants
  for update to authenticated using (public.is_collection_member(collection_id)) with check (public.is_collection_member(collection_id));
drop policy if exists "members can delete restaurants" on public.restaurants;
create policy "members can delete restaurants" on public.restaurants
  for delete to authenticated using (public.is_collection_member(collection_id));

-- Visits: both members can see all check-ins, but a user can only manage their own check-in.
drop policy if exists "members can read visits" on public.visits;
create policy "members can read visits" on public.visits
  for select to authenticated using (
    exists (select 1 from public.restaurants r where r.id = restaurant_id and public.is_collection_member(r.collection_id))
  );
drop policy if exists "users can add own visits" on public.visits;
create policy "users can add own visits" on public.visits
  for insert to authenticated with check (
    user_id = auth.uid() and exists (
      select 1 from public.restaurants r where r.id = restaurant_id and public.is_collection_member(r.collection_id)
    )
  );
drop policy if exists "users can edit own visits" on public.visits;
create policy "users can edit own visits" on public.visits
  for update to authenticated using (
    user_id = auth.uid() and exists (
      select 1 from public.restaurants r where r.id = restaurant_id and public.is_collection_member(r.collection_id)
    )
  ) with check (
    user_id = auth.uid() and exists (
      select 1 from public.restaurants r where r.id = restaurant_id and public.is_collection_member(r.collection_id)
    )
  );
drop policy if exists "users can delete own visits" on public.visits;
create policy "users can delete own visits" on public.visits
  for delete to authenticated using (
    user_id = auth.uid() and exists (
      select 1 from public.restaurants r where r.id = restaurant_id and public.is_collection_member(r.collection_id)
    )
  );

-- Table grants for the authenticated frontend role.
grant select on public.collections, public.members, public.restaurants, public.visits to authenticated;
grant insert, update, delete on public.restaurants to authenticated;
grant insert, update, delete on public.visits to authenticated;

-- Realtime: enable the three tables used by the app (ignore if already added).
do $$
begin
  alter publication supabase_realtime add table public.restaurants;
exception when duplicate_object then null;
when undefined_object then null;
end $$;
do $$
begin
  alter publication supabase_realtime add table public.visits;
exception when duplicate_object then null;
when undefined_object then null;
end $$;
do $$
begin
  alter publication supabase_realtime add table public.members;
exception when duplicate_object then null;
when undefined_object then null;
end $$;

-- migrate-v3.sql

-- НАШИ МАКИ v3: группы любого размера + общие рестораны и личные посещения.
-- Для существующей базы запусти этот файл целиком как один запрос (DO-блок).
-- Старые таблицы restaurants и visits сохраняются; данные копируются в новую модель.

DO $migration$
BEGIN
  EXECUTE 'ALTER TABLE public.restaurants ADD COLUMN IF NOT EXISTS osm_type text';
  EXECUTE 'ALTER TABLE public.restaurants ADD COLUMN IF NOT EXISTS osm_id bigint';

  EXECUTE $ddl$
    CREATE TABLE IF NOT EXISTS public.restaurant_catalog (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      source text NOT NULL,
      source_id text NOT NULL,
      name text NOT NULL DEFAULT 'Вкусно — и точка',
      city text NOT NULL DEFAULT '',
      region text NOT NULL DEFAULT '',
      address text NOT NULL DEFAULT '',
      lat double precision,
      lng double precision,
      note text NOT NULL DEFAULT '',
      osm_type text,
      osm_id bigint,
      metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
      created_at timestamptz NOT NULL DEFAULT now(),
      updated_at timestamptz NOT NULL DEFAULT now(),
      CONSTRAINT restaurant_catalog_source_unique UNIQUE (source, source_id),
      CONSTRAINT restaurant_catalog_lat_range CHECK (lat IS NULL OR lat BETWEEN -90 AND 90),
      CONSTRAINT restaurant_catalog_lng_range CHECK (lng IS NULL OR lng BETWEEN -180 AND 180),
      CONSTRAINT restaurant_catalog_coordinates_pair CHECK ((lat IS NULL AND lng IS NULL) OR (lat IS NOT NULL AND lng IS NOT NULL))
    )
  $ddl$;

  EXECUTE $ddl$
    CREATE TABLE IF NOT EXISTS public.collection_places (
      collection_id uuid NOT NULL REFERENCES public.collections(id) ON DELETE CASCADE,
      restaurant_id uuid NOT NULL REFERENCES public.restaurant_catalog(id) ON DELETE CASCADE,
      added_by uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
      created_at timestamptz NOT NULL DEFAULT now(),
      PRIMARY KEY (collection_id, restaurant_id)
    )
  $ddl$;

  EXECUTE $ddl$
    CREATE TABLE IF NOT EXISTS public.place_visits (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      restaurant_id uuid NOT NULL REFERENCES public.restaurant_catalog(id) ON DELETE CASCADE,
      user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
      visited_on date NOT NULL DEFAULT current_date,
      note text NOT NULL DEFAULT '',
      created_at timestamptz NOT NULL DEFAULT now(),
      CONSTRAINT place_visits_user_restaurant_unique UNIQUE (restaurant_id, user_id)
    )
  $ddl$;

  -- Import old restaurant rows. OSM locations with the same OSM ID become one
  -- canonical place across groups; manually entered legacy rows remain distinct.
  EXECUTE $data$
    INSERT INTO public.restaurant_catalog
      (source, source_id, name, city, region, address, lat, lng, note, osm_type, osm_id, created_at)
    SELECT DISTINCT ON (source, source_id)
      source, source_id, name, city, region, address, lat, lng, note, osm_type, osm_id, created_at
    FROM (
      SELECT
        CASE WHEN r.osm_id IS NOT NULL THEN 'osm' ELSE 'legacy' END AS source,
        CASE
          WHEN r.osm_id IS NOT NULL THEN coalesce(nullif(r.osm_type, ''), 'node') || ':' || r.osm_id::text
          ELSE 'legacy:' || r.id::text
        END AS source_id,
        coalesce(r.name, 'Вкусно — и точка') AS name,
        coalesce(r.city, '') AS city,
        coalesce(r.region, '') AS region,
        coalesce(r.address, '') AS address,
        r.lat, r.lng,
        coalesce(r.note, '') AS note,
        r.osm_type, r.osm_id,
        coalesce(r.created_at, now()) AS created_at
      FROM public.restaurants r
    ) old_places
    ORDER BY source, source_id, created_at
    ON CONFLICT (source, source_id) DO NOTHING
  $data$;

  -- Restore which groups contained each old restaurant.
  EXECUTE $links$
    INSERT INTO public.collection_places (collection_id, restaurant_id, added_by, created_at)
    SELECT
      r.collection_id,
      c.id,
      r.added_by,
      coalesce(r.created_at, now())
    FROM public.restaurants r
    JOIN public.restaurant_catalog c
      ON c.source = CASE WHEN r.osm_id IS NOT NULL THEN 'osm' ELSE 'legacy' END
     AND c.source_id = CASE
       WHEN r.osm_id IS NOT NULL THEN coalesce(nullif(r.osm_type, ''), 'node') || ':' || r.osm_id::text
       ELSE 'legacy:' || r.id::text
     END
    ON CONFLICT (collection_id, restaurant_id) DO NOTHING
  $links$;

  -- For every existing account, carry the union of its group's map places into
  -- each other group the account already belongs to.
  EXECUTE $backfill$
    INSERT INTO public.collection_places (collection_id, restaurant_id, added_by)
    SELECT
      target_member.collection_id,
      source_place.restaurant_id,
      target_member.user_id
    FROM public.members target_member
    JOIN public.members source_member
      ON source_member.user_id = target_member.user_id
    JOIN public.collection_places source_place
      ON source_place.collection_id = source_member.collection_id
    WHERE source_member.collection_id <> target_member.collection_id
    GROUP BY target_member.collection_id, source_place.restaurant_id, target_member.user_id
    ON CONFLICT (collection_id, restaurant_id) DO NOTHING
  $backfill$;

  -- Migrate personal check-ins to canonical place IDs. If duplicate legacy
  -- copies existed in different groups, keep the earliest visit date.
  EXECUTE $visits$
    INSERT INTO public.place_visits (restaurant_id, user_id, visited_on, note, created_at)
    SELECT
      c.id,
      v.user_id,
      min(v.visited_on),
      coalesce(max(nullif(v.note, '')), ''),
      min(coalesce(v.created_at, now()))
    FROM public.visits v
    JOIN public.restaurants r ON r.id = v.restaurant_id
    JOIN public.restaurant_catalog c
      ON c.source = CASE WHEN r.osm_id IS NOT NULL THEN 'osm' ELSE 'legacy' END
     AND c.source_id = CASE
       WHEN r.osm_id IS NOT NULL THEN coalesce(nullif(r.osm_type, ''), 'node') || ':' || r.osm_id::text
       ELSE 'legacy:' || r.id::text
     END
    GROUP BY c.id, v.user_id
    ON CONFLICT (restaurant_id, user_id) DO NOTHING
  $visits$;

  EXECUTE 'CREATE INDEX IF NOT EXISTS restaurant_catalog_city_idx ON public.restaurant_catalog (city)';
  EXECUTE 'CREATE INDEX IF NOT EXISTS collection_places_restaurant_idx ON public.collection_places (restaurant_id)';
  EXECUTE 'CREATE INDEX IF NOT EXISTS place_visits_user_idx ON public.place_visits (user_id)';
  EXECUTE 'CREATE INDEX IF NOT EXISTS place_visits_restaurant_idx ON public.place_visits (restaurant_id)';

  -- Safe helper: a user may see a visit when the restaurant belongs to any
  -- group that the user is also in. This is what makes personal visits global.
  EXECUTE $function$
    CREATE OR REPLACE FUNCTION public.is_restaurant_in_my_groups(p_restaurant_id uuid)
    RETURNS boolean
    LANGUAGE sql
    STABLE
    SECURITY DEFINER
    SET search_path = public
    AS $body$
      SELECT EXISTS (
        SELECT 1
        FROM public.collection_places cp
        JOIN public.members m ON m.collection_id = cp.collection_id
        WHERE cp.restaurant_id = p_restaurant_id
          AND m.user_id = auth.uid()
      );
    $body$
  $function$;

  EXECUTE 'REVOKE ALL ON FUNCTION public.is_restaurant_in_my_groups(uuid) FROM public';
  EXECUTE 'GRANT EXECUTE ON FUNCTION public.is_restaurant_in_my_groups(uuid) TO authenticated';

  EXECUTE 'ALTER TABLE public.restaurant_catalog ENABLE ROW LEVEL SECURITY';
  EXECUTE 'ALTER TABLE public.collection_places ENABLE ROW LEVEL SECURITY';
  EXECUTE 'ALTER TABLE public.place_visits ENABLE ROW LEVEL SECURITY';

  EXECUTE 'DROP POLICY IF EXISTS "authenticated can read restaurant catalogue" ON public.restaurant_catalog';
  EXECUTE 'CREATE POLICY "authenticated can read restaurant catalogue" ON public.restaurant_catalog FOR SELECT TO authenticated USING (true)';
  EXECUTE 'DROP POLICY IF EXISTS "authenticated can add restaurant catalogue items" ON public.restaurant_catalog';
  EXECUTE 'CREATE POLICY "authenticated can add restaurant catalogue items" ON public.restaurant_catalog FOR INSERT TO authenticated WITH CHECK (auth.uid() IS NOT NULL)';
  EXECUTE 'DROP POLICY IF EXISTS "authenticated can update restaurant catalogue items" ON public.restaurant_catalog';
  EXECUTE 'CREATE POLICY "authenticated can update restaurant catalogue items" ON public.restaurant_catalog FOR UPDATE TO authenticated USING (auth.uid() IS NOT NULL) WITH CHECK (auth.uid() IS NOT NULL)';

  EXECUTE 'DROP POLICY IF EXISTS "group members can read group places" ON public.collection_places';
  EXECUTE 'CREATE POLICY "group members can read group places" ON public.collection_places FOR SELECT TO authenticated USING (public.is_collection_member(collection_id))';
  EXECUTE 'DROP POLICY IF EXISTS "group members can add group places" ON public.collection_places';
  EXECUTE 'CREATE POLICY "group members can add group places" ON public.collection_places FOR INSERT TO authenticated WITH CHECK (public.is_collection_member(collection_id) AND added_by = auth.uid())';
  EXECUTE 'DROP POLICY IF EXISTS "group members can remove group places" ON public.collection_places';
  EXECUTE 'CREATE POLICY "group members can remove group places" ON public.collection_places FOR DELETE TO authenticated USING (public.is_collection_member(collection_id))';

  EXECUTE 'DROP POLICY IF EXISTS "group members can read shared place visits" ON public.place_visits';
  EXECUTE 'CREATE POLICY "group members can read shared place visits" ON public.place_visits FOR SELECT TO authenticated USING (public.is_restaurant_in_my_groups(restaurant_id))';
  EXECUTE 'DROP POLICY IF EXISTS "users can add their own shared visits" ON public.place_visits';
  EXECUTE 'CREATE POLICY "users can add their own shared visits" ON public.place_visits FOR INSERT TO authenticated WITH CHECK (user_id = auth.uid() AND public.is_restaurant_in_my_groups(restaurant_id))';
  EXECUTE 'DROP POLICY IF EXISTS "users can edit their own shared visits" ON public.place_visits';
  EXECUTE 'CREATE POLICY "users can edit their own shared visits" ON public.place_visits FOR UPDATE TO authenticated USING (user_id = auth.uid() AND public.is_restaurant_in_my_groups(restaurant_id)) WITH CHECK (user_id = auth.uid() AND public.is_restaurant_in_my_groups(restaurant_id))';
  EXECUTE 'DROP POLICY IF EXISTS "users can delete their own shared visits" ON public.place_visits';
  EXECUTE 'CREATE POLICY "users can delete their own shared visits" ON public.place_visits FOR DELETE TO authenticated USING (user_id = auth.uid() AND public.is_restaurant_in_my_groups(restaurant_id))';

  EXECUTE 'GRANT SELECT, INSERT, UPDATE ON public.restaurant_catalog TO authenticated';
  EXECUTE 'GRANT SELECT, INSERT, DELETE ON public.collection_places TO authenticated';
  EXECUTE 'GRANT SELECT, INSERT, UPDATE, DELETE ON public.place_visits TO authenticated';

  -- New groups inherit the current user's shared place set from their other groups.
  EXECUTE $function$
    CREATE OR REPLACE FUNCTION public.create_collection(p_name text, p_display_name text)
    RETURNS TABLE(collection_id uuid, invite_code text)
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path = public, extensions
    AS $body$
    DECLARE
      v_collection_id uuid := gen_random_uuid();
      v_invite_code text;
      v_name text := coalesce(nullif(trim(p_name), ''), 'Наши Маки');
      v_display_name text := coalesce(nullif(trim(p_display_name), ''), 'Я');
    BEGIN
      IF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'Нужно войти в аккаунт';
      END IF;
      LOOP
        v_invite_code := upper(substr(encode(gen_random_bytes(6), 'hex'), 1, 8));
        EXIT WHEN NOT EXISTS (
          SELECT 1 FROM public.collections c WHERE c.invite_code = v_invite_code
        );
      END LOOP;

      INSERT INTO public.collections(id, name, invite_code, created_by)
      VALUES (v_collection_id, v_name, v_invite_code, auth.uid());

      INSERT INTO public.members(collection_id, user_id, display_name, role)
      VALUES (v_collection_id, auth.uid(), v_display_name, 'owner');

      INSERT INTO public.collection_places(collection_id, restaurant_id, added_by)
      SELECT v_collection_id, cp.restaurant_id, auth.uid()
      FROM public.collection_places cp
      JOIN public.members m ON m.collection_id = cp.collection_id
      WHERE m.user_id = auth.uid()
      GROUP BY cp.restaurant_id
      ON CONFLICT (collection_id, restaurant_id) DO NOTHING;

      RETURN QUERY SELECT v_collection_id, v_invite_code;
    END;
    $body$
  $function$;

  EXECUTE 'REVOKE ALL ON FUNCTION public.create_collection(text, text) FROM public';
  EXECUTE 'GRANT EXECUTE ON FUNCTION public.create_collection(text, text) TO authenticated';

  -- Remove the old hard limit of two members. Invitation codes still control joining.
  EXECUTE $function$
    CREATE OR REPLACE FUNCTION public.join_collection(p_invite_code text, p_display_name text)
    RETURNS uuid
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path = public
    AS $body$
    DECLARE
      v_collection_id uuid;
      v_display_name text := coalesce(nullif(trim(p_display_name), ''), 'Участник');
    BEGIN
      IF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'Нужно войти в аккаунт';
      END IF;

      SELECT c.id INTO v_collection_id
      FROM public.collections c
      WHERE upper(c.invite_code) = upper(trim(p_invite_code))
      FOR UPDATE;

      IF v_collection_id IS NULL THEN
        RAISE EXCEPTION 'Код приглашения не найден';
      END IF;

      INSERT INTO public.members(collection_id, user_id, display_name, role)
      VALUES (v_collection_id, auth.uid(), v_display_name, 'member')
      ON CONFLICT (collection_id, user_id)
      DO UPDATE SET display_name = excluded.display_name;

      -- Bring the user's existing personal map into the group they just joined.
      INSERT INTO public.collection_places(collection_id, restaurant_id, added_by)
      SELECT v_collection_id, cp.restaurant_id, auth.uid()
      FROM public.collection_places cp
      JOIN public.members m ON m.collection_id = cp.collection_id
      WHERE m.user_id = auth.uid()
        AND cp.collection_id <> v_collection_id
      GROUP BY cp.restaurant_id
      ON CONFLICT (collection_id, restaurant_id) DO NOTHING;

      RETURN v_collection_id;
    END;
    $body$
  $function$;

  EXECUTE 'REVOKE ALL ON FUNCTION public.join_collection(text, text) FROM public';
  EXECUTE 'GRANT EXECUTE ON FUNCTION public.join_collection(text, text) TO authenticated';

  BEGIN
    EXECUTE 'ALTER PUBLICATION supabase_realtime ADD TABLE public.restaurant_catalog';
  EXCEPTION WHEN duplicate_object OR undefined_object THEN NULL;
  END;
  BEGIN
    EXECUTE 'ALTER PUBLICATION supabase_realtime ADD TABLE public.collection_places';
  EXCEPTION WHEN duplicate_object OR undefined_object THEN NULL;
  END;
  BEGIN
    EXECUTE 'ALTER PUBLICATION supabase_realtime ADD TABLE public.place_visits';
  EXCEPTION WHEN duplicate_object OR undefined_object THEN NULL;
  END;

  PERFORM pg_notify('pgrst', 'reload schema');
END
$migration$;

-- migrate-v4.sql

-- v4: every group is a pair (the current user + at most one other person).
-- Personal visits remain in place_visits and are shared across all groups
-- each account belongs to; this migration only limits membership per group.
DO $migration$
BEGIN
  EXECUTE $function$
    CREATE OR REPLACE FUNCTION public.enforce_two_person_group()
    RETURNS trigger
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path = public
    AS $body$
    DECLARE
      v_member_count integer;
    BEGIN
      -- Serialize joins for the same group to prevent two simultaneous invites
      -- from both occupying the final slot.
      PERFORM 1 FROM public.collections WHERE id = NEW.collection_id FOR UPDATE;

      -- Rejoining or updating an existing membership must remain allowed.
      IF EXISTS (
        SELECT 1 FROM public.members
        WHERE collection_id = NEW.collection_id
          AND user_id = NEW.user_id
      ) THEN
        RETURN NEW;
      END IF;

      SELECT count(*) INTO v_member_count
      FROM public.members
      WHERE collection_id = NEW.collection_id;

      IF v_member_count >= 2 THEN
        RAISE EXCEPTION 'В этой группе уже два участника. Создай другую группу или используй другую ссылку.'
          USING ERRCODE = '23514';
      END IF;

      RETURN NEW;
    END;
    $body$
  $function$;

  EXECUTE 'REVOKE ALL ON FUNCTION public.enforce_two_person_group() FROM public';
  EXECUTE 'GRANT EXECUTE ON FUNCTION public.enforce_two_person_group() TO authenticated';

  EXECUTE 'DROP TRIGGER IF EXISTS members_two_person_limit ON public.members';
  EXECUTE 'CREATE TRIGGER members_two_person_limit BEFORE INSERT ON public.members FOR EACH ROW EXECUTE FUNCTION public.enforce_two_person_group()';

  -- Keep the RPC's error clear even when called from the invite form.
  EXECUTE $function$
    CREATE OR REPLACE FUNCTION public.join_collection(p_invite_code text, p_display_name text)
    RETURNS uuid
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path = public
    AS $body$
    DECLARE
      v_collection_id uuid;
      v_display_name text := coalesce(nullif(trim(p_display_name), ''), 'Участник');
      v_member_count integer;
    BEGIN
      IF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'Нужно войти в аккаунт';
      END IF;

      SELECT c.id INTO v_collection_id
      FROM public.collections c
      WHERE upper(c.invite_code) = upper(trim(p_invite_code))
      FOR UPDATE;

      IF v_collection_id IS NULL THEN
        RAISE EXCEPTION 'Код приглашения не найден';
      END IF;

      IF EXISTS (
        SELECT 1 FROM public.members
        WHERE collection_id = v_collection_id AND user_id = auth.uid()
      ) THEN
        UPDATE public.members
        SET display_name = v_display_name
        WHERE collection_id = v_collection_id AND user_id = auth.uid();
        RETURN v_collection_id;
      END IF;

      SELECT count(*) INTO v_member_count
      FROM public.members
      WHERE collection_id = v_collection_id;

      IF v_member_count >= 2 THEN
        RAISE EXCEPTION 'В этой группе уже два участника. Создай другую группу или используй другую ссылку.';
      END IF;

      INSERT INTO public.members(collection_id, user_id, display_name, role)
      VALUES (v_collection_id, auth.uid(), v_display_name, 'member');

      -- Import the joining user's personal map into this pair.
      INSERT INTO public.collection_places(collection_id, restaurant_id, added_by)
      SELECT v_collection_id, cp.restaurant_id, auth.uid()
      FROM public.collection_places cp
      JOIN public.members m ON m.collection_id = cp.collection_id
      WHERE m.user_id = auth.uid()
        AND cp.collection_id <> v_collection_id
      GROUP BY cp.restaurant_id
      ON CONFLICT (collection_id, restaurant_id) DO NOTHING;

      RETURN v_collection_id;
    END;
    $body$
  $function$;

  EXECUTE 'REVOKE ALL ON FUNCTION public.join_collection(text, text) FROM public';
  EXECUTE 'GRANT EXECUTE ON FUNCTION public.join_collection(text, text) TO authenticated';

  PERFORM pg_notify('pgrst', 'reload schema');
END
$migration$;

-- migrate-v7.sql

-- МЗС v7: fix group creation, carry only visited Macs, and unify personal impressions.
-- Run this whole script once in Supabase SQL Editor after v3/v4.
-- This migration includes the v6 ratings table and v5 group-local names, so it can
-- also be used when v5 or v6 has not yet been applied.



ALTER TABLE public.collection_places
  ADD COLUMN IF NOT EXISTS custom_name text NOT NULL DEFAULT 'Мак';

UPDATE public.collection_places
SET custom_name = 'Мак'
WHERE custom_name IS NULL OR btrim(custom_name) = '';

DROP POLICY IF EXISTS "group members can rename group places" ON public.collection_places;
CREATE POLICY "group members can rename group places"
  ON public.collection_places
  FOR UPDATE
  TO authenticated
  USING (public.is_collection_member(collection_places.collection_id))
  WITH CHECK (public.is_collection_member(collection_places.collection_id));

GRANT UPDATE (custom_name) ON public.collection_places TO authenticated;

CREATE TABLE IF NOT EXISTS public.place_ratings (
  restaurant_id uuid NOT NULL REFERENCES public.restaurant_catalog(id) ON DELETE CASCADE,
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  room smallint NOT NULL CHECK (room BETWEEN 1 AND 5),
  location smallint NOT NULL CHECK (location BETWEEN 1 AND 5),
  food smallint NOT NULL CHECK (food BETWEEN 1 AND 5),
  vibe smallint NOT NULL CHECK (vibe BETWEEN 1 AND 5),
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (restaurant_id, user_id)
);

CREATE INDEX IF NOT EXISTS place_ratings_user_idx
  ON public.place_ratings (user_id);

ALTER TABLE public.place_ratings ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "group members can read place ratings" ON public.place_ratings;
CREATE POLICY "group members can read place ratings"
  ON public.place_ratings
  FOR SELECT
  TO authenticated
  USING (public.is_restaurant_in_my_groups(restaurant_id));

DROP POLICY IF EXISTS "users can add own place ratings" ON public.place_ratings;
CREATE POLICY "users can add own place ratings"
  ON public.place_ratings
  FOR INSERT
  TO authenticated
  WITH CHECK (
    user_id = auth.uid()
    AND public.is_restaurant_in_my_groups(restaurant_id)
  );

DROP POLICY IF EXISTS "users can edit own place ratings" ON public.place_ratings;
CREATE POLICY "users can edit own place ratings"
  ON public.place_ratings
  FOR UPDATE
  TO authenticated
  USING (
    user_id = auth.uid()
    AND public.is_restaurant_in_my_groups(restaurant_id)
  )
  WITH CHECK (
    user_id = auth.uid()
    AND public.is_restaurant_in_my_groups(restaurant_id)
  );

DROP POLICY IF EXISTS "users can delete own place ratings" ON public.place_ratings;
CREATE POLICY "users can delete own place ratings"
  ON public.place_ratings
  FOR DELETE
  TO authenticated
  USING (
    user_id = auth.uid()
    AND public.is_restaurant_in_my_groups(restaurant_id)
  );

GRANT SELECT, INSERT, UPDATE, DELETE ON public.place_ratings TO authenticated;

-- Existing ratings imply an actual personal impression; preserve the timestamp date.
INSERT INTO public.place_visits (restaurant_id, user_id, visited_on, note, created_at)
SELECT
  rating.restaurant_id,
  rating.user_id,
  COALESCE(rating.updated_at::date, CURRENT_DATE),
  '',
  COALESCE(rating.updated_at, now())
FROM public.place_ratings AS rating
ON CONFLICT (restaurant_id, user_id) DO NOTHING;

-- Put every personally visited restaurant into each group its user belongs to.
INSERT INTO public.collection_places (collection_id, restaurant_id, added_by)
SELECT member.collection_id, visit.restaurant_id, member.user_id
FROM public.members AS member
JOIN public.place_visits AS visit ON visit.user_id = member.user_id
GROUP BY member.collection_id, visit.restaurant_id, member.user_id
ON CONFLICT DO NOTHING;

-- Remove stale links that none of the group's current members has personally visited.
DELETE FROM public.collection_places AS group_place
WHERE NOT EXISTS (
  SELECT 1
  FROM public.members AS member
  JOIN public.place_visits AS visit
    ON visit.user_id = member.user_id
   AND visit.restaurant_id = group_place.restaurant_id
  WHERE member.collection_id = group_place.collection_id
);

-- The old OUT column name collection_id collided with ON CONFLICT (collection_id, ...).
-- Keep the response column expected by the app, but use target-less ON CONFLICT.
CREATE OR REPLACE FUNCTION public.create_collection(p_name text, p_display_name text)
RETURNS TABLE(collection_id uuid, invite_code text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $function$
DECLARE
  v_collection_id uuid := gen_random_uuid();
  v_invite_code text;
  v_name text := COALESCE(NULLIF(trim(p_name), ''), 'Наши Маки');
  v_display_name text := COALESCE(NULLIF(trim(p_display_name), ''), 'Я');
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Нужно войти в аккаунт';
  END IF;

  LOOP
    v_invite_code := upper(substr(encode(gen_random_bytes(6), 'hex'), 1, 8));
    EXIT WHEN NOT EXISTS (
      SELECT 1 FROM public.collections AS c WHERE c.invite_code = v_invite_code
    );
  END LOOP;

  INSERT INTO public.collections (id, name, invite_code, created_by)
  VALUES (v_collection_id, v_name, v_invite_code, auth.uid());

  INSERT INTO public.members (collection_id, user_id, display_name, role)
  VALUES (v_collection_id, auth.uid(), v_display_name, 'owner');

  INSERT INTO public.collection_places (collection_id, restaurant_id, added_by)
  SELECT v_collection_id, visit.restaurant_id, auth.uid()
  FROM public.place_visits AS visit
  WHERE visit.user_id = auth.uid()
  ON CONFLICT DO NOTHING;

  RETURN QUERY SELECT v_collection_id, v_invite_code;
END;
$function$;

REVOKE ALL ON FUNCTION public.create_collection(text, text) FROM public;
GRANT EXECUTE ON FUNCTION public.create_collection(text, text) TO authenticated;

CREATE OR REPLACE FUNCTION public.join_collection(p_invite_code text, p_display_name text)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_collection_id uuid;
  v_display_name text := COALESCE(NULLIF(trim(p_display_name), ''), 'Участник');
  v_member_count integer;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Нужно войти в аккаунт';
  END IF;

  SELECT c.id INTO v_collection_id
  FROM public.collections AS c
  WHERE upper(c.invite_code) = upper(trim(p_invite_code))
  FOR UPDATE;

  IF v_collection_id IS NULL THEN
    RAISE EXCEPTION 'Код приглашения не найден';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.members AS existing_member
    WHERE existing_member.collection_id = v_collection_id
      AND existing_member.user_id = auth.uid()
  ) THEN
    UPDATE public.members AS existing_member
    SET display_name = v_display_name
    WHERE existing_member.collection_id = v_collection_id
      AND existing_member.user_id = auth.uid();
    RETURN v_collection_id;
  END IF;

  SELECT count(*) INTO v_member_count
  FROM public.members AS existing_member
  WHERE existing_member.collection_id = v_collection_id;

  IF v_member_count >= 2 THEN
    RAISE EXCEPTION 'В этой группе уже два участника. Создай другую группу или используй другую ссылку.';
  END IF;

  INSERT INTO public.members (collection_id, user_id, display_name, role)
  VALUES (v_collection_id, auth.uid(), v_display_name, 'member');

  INSERT INTO public.collection_places (collection_id, restaurant_id, added_by)
  SELECT v_collection_id, visit.restaurant_id, auth.uid()
  FROM public.place_visits AS visit
  WHERE visit.user_id = auth.uid()
  ON CONFLICT DO NOTHING;

  RETURN v_collection_id;
END;
$function$;

REVOKE ALL ON FUNCTION public.join_collection(text, text) FROM public;
GRANT EXECUTE ON FUNCTION public.join_collection(text, text) TO authenticated;

DO $publication$
BEGIN
  BEGIN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.place_ratings;
  EXCEPTION WHEN duplicate_object OR undefined_object THEN NULL;
  END;
END;
$publication$;

-- migrate-v8.sql

-- МЗС v8: remember removed Macs so they never get auto-imported again.
-- Also clean up links that v7 recreated in pre-existing groups from older visit rows.
-- Run once after migrate-v7.sql in Supabase SQL Editor.



CREATE TABLE IF NOT EXISTS public.place_exclusions (
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  restaurant_id uuid NOT NULL REFERENCES public.restaurant_catalog(id) ON DELETE CASCADE,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (user_id, restaurant_id)
);

CREATE INDEX IF NOT EXISTS place_exclusions_restaurant_idx
  ON public.place_exclusions (restaurant_id);

ALTER TABLE public.place_exclusions ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "users can read own place exclusions" ON public.place_exclusions;
CREATE POLICY "users can read own place exclusions"
  ON public.place_exclusions
  FOR SELECT
  TO authenticated
  USING (user_id = auth.uid());

DROP POLICY IF EXISTS "users can add own place exclusions" ON public.place_exclusions;
CREATE POLICY "users can add own place exclusions"
  ON public.place_exclusions
  FOR INSERT
  TO authenticated
  WITH CHECK (user_id = auth.uid());

DROP POLICY IF EXISTS "users can remove own place exclusions" ON public.place_exclusions;
CREATE POLICY "users can remove own place exclusions"
  ON public.place_exclusions
  FOR DELETE
  TO authenticated
  USING (user_id = auth.uid());

GRANT SELECT, INSERT, DELETE ON public.place_exclusions TO authenticated;

-- v7 inserted these links into groups that already existed, after a user's
-- personal visit row had already been created. Normal app additions create the
-- group link first and the visit after it. Newly created groups share the same
-- transaction timestamp, so they are excluded from this cleanup.
INSERT INTO public.place_exclusions (user_id, restaurant_id)
SELECT DISTINCT member.user_id, group_place.restaurant_id
FROM public.collection_places AS group_place
JOIN public.collections AS collection
  ON collection.id = group_place.collection_id
JOIN public.members AS member
  ON member.collection_id = group_place.collection_id
JOIN public.place_visits AS visit
  ON visit.restaurant_id = group_place.restaurant_id
 AND visit.user_id = member.user_id
WHERE group_place.created_at > visit.created_at
  AND collection.created_at < group_place.created_at
ON CONFLICT (user_id, restaurant_id) DO NOTHING;

-- Remove the matching v7-restored links from all groups the excluded user belongs to.
DELETE FROM public.collection_places AS group_place
USING public.members AS member, public.place_exclusions AS exclusion
WHERE member.collection_id = group_place.collection_id
  AND member.user_id = exclusion.user_id
  AND group_place.restaurant_id = exclusion.restaurant_id;

-- New groups only inherit personal visits that have not been explicitly removed.
CREATE OR REPLACE FUNCTION public.create_collection(p_name text, p_display_name text)
RETURNS TABLE(collection_id uuid, invite_code text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $function$
DECLARE
  v_collection_id uuid := gen_random_uuid();
  v_invite_code text;
  v_name text := COALESCE(NULLIF(trim(p_name), ''), 'Наши Маки');
  v_display_name text := COALESCE(NULLIF(trim(p_display_name), ''), 'Я');
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Нужно войти в аккаунт';
  END IF;

  LOOP
    v_invite_code := upper(substr(encode(gen_random_bytes(6), 'hex'), 1, 8));
    EXIT WHEN NOT EXISTS (
      SELECT 1 FROM public.collections AS c WHERE c.invite_code = v_invite_code
    );
  END LOOP;

  INSERT INTO public.collections (id, name, invite_code, created_by)
  VALUES (v_collection_id, v_name, v_invite_code, auth.uid());

  INSERT INTO public.members (collection_id, user_id, display_name, role)
  VALUES (v_collection_id, auth.uid(), v_display_name, 'owner');

  INSERT INTO public.collection_places (collection_id, restaurant_id, added_by)
  SELECT v_collection_id, visit.restaurant_id, auth.uid()
  FROM public.place_visits AS visit
  WHERE visit.user_id = auth.uid()
    AND NOT EXISTS (
      SELECT 1 FROM public.place_exclusions AS exclusion
      WHERE exclusion.user_id = auth.uid()
        AND exclusion.restaurant_id = visit.restaurant_id
    )
  ON CONFLICT DO NOTHING;

  RETURN QUERY SELECT v_collection_id, v_invite_code;
END;
$function$;

REVOKE ALL ON FUNCTION public.create_collection(text, text) FROM public;
GRANT EXECUTE ON FUNCTION public.create_collection(text, text) TO authenticated;

CREATE OR REPLACE FUNCTION public.join_collection(p_invite_code text, p_display_name text)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_collection_id uuid;
  v_display_name text := COALESCE(NULLIF(trim(p_display_name), ''), 'Участник');
  v_member_count integer;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Нужно войти в аккаунт';
  END IF;

  SELECT c.id INTO v_collection_id
  FROM public.collections AS c
  WHERE upper(c.invite_code) = upper(trim(p_invite_code))
  FOR UPDATE;

  IF v_collection_id IS NULL THEN
    RAISE EXCEPTION 'Код приглашения не найден';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.members AS existing_member
    WHERE existing_member.collection_id = v_collection_id
      AND existing_member.user_id = auth.uid()
  ) THEN
    UPDATE public.members AS existing_member
    SET display_name = v_display_name
    WHERE existing_member.collection_id = v_collection_id
      AND existing_member.user_id = auth.uid();
    RETURN v_collection_id;
  END IF;

  SELECT count(*) INTO v_member_count
  FROM public.members AS existing_member
  WHERE existing_member.collection_id = v_collection_id;

  IF v_member_count >= 2 THEN
    RAISE EXCEPTION 'В этой группе уже два участника. Создай другую группу или используй другую ссылку.';
  END IF;

  INSERT INTO public.members (collection_id, user_id, display_name, role)
  VALUES (v_collection_id, auth.uid(), v_display_name, 'member');

  INSERT INTO public.collection_places (collection_id, restaurant_id, added_by)
  SELECT v_collection_id, visit.restaurant_id, auth.uid()
  FROM public.place_visits AS visit
  WHERE visit.user_id = auth.uid()
    AND NOT EXISTS (
      SELECT 1 FROM public.place_exclusions AS exclusion
      WHERE exclusion.user_id = auth.uid()
        AND exclusion.restaurant_id = visit.restaurant_id
    )
  ON CONFLICT DO NOTHING;

  RETURN v_collection_id;
END;
$function$;

REVOKE ALL ON FUNCTION public.join_collection(text, text) FROM public;
GRANT EXECUTE ON FUNCTION public.join_collection(text, text) TO authenticated;

-- migrate-v9.sql

-- МЗС v9: safe group exit with ownership transfer.
-- Run once after migrate-v8.sql. Personal visits and ratings are not deleted.



CREATE OR REPLACE FUNCTION public.leave_collection(p_collection_id uuid)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_created_by uuid;
  v_actor_role text;
  v_next_owner uuid;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Нужно войти в аккаунт';
  END IF;

  SELECT collection.created_by
  INTO v_created_by
  FROM public.collections AS collection
  WHERE collection.id = p_collection_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Группа не найдена';
  END IF;

  SELECT member.role
  INTO v_actor_role
  FROM public.members AS member
  WHERE member.collection_id = p_collection_id
    AND member.user_id = auth.uid()
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Ты уже не состоишь в этой группе';
  END IF;

  IF v_actor_role = 'owner' OR v_created_by = auth.uid() THEN
    SELECT member.user_id
    INTO v_next_owner
    FROM public.members AS member
    WHERE member.collection_id = p_collection_id
      AND member.user_id <> auth.uid()
    ORDER BY member.joined_at, member.user_id
    LIMIT 1;

    IF v_next_owner IS NOT NULL THEN
      UPDATE public.members
      SET role = 'owner'
      WHERE collection_id = p_collection_id
        AND user_id = v_next_owner;

      UPDATE public.collections
      SET created_by = v_next_owner
      WHERE id = p_collection_id;
    END IF;
  END IF;

  DELETE FROM public.members
  WHERE collection_id = p_collection_id
    AND user_id = auth.uid();

  IF NOT EXISTS (
    SELECT 1 FROM public.members AS member
    WHERE member.collection_id = p_collection_id
  ) THEN
    DELETE FROM public.collections WHERE id = p_collection_id;
    RETURN 'deleted';
  END IF;

  IF v_next_owner IS NOT NULL THEN
    RETURN 'transferred';
  END IF;

  RETURN 'left';
END;
$function$;

REVOKE ALL ON FUNCTION public.leave_collection(uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.leave_collection(uuid) TO authenticated;

-- migrate-v10.sql

-- МЗС v10: private profile avatars and a lightweight database activity endpoint.
-- Run once after migrate-v9.sql. Existing visits, ratings and group data are not changed.



CREATE TABLE IF NOT EXISTS public.user_profiles (
  user_id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  avatar_path text,
  updated_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.user_profiles ENABLE ROW LEVEL SECURITY;

CREATE OR REPLACE FUNCTION public.can_view_user_avatar(p_user_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $function$
  SELECT p_user_id = auth.uid()
    OR EXISTS (
      SELECT 1
      FROM public.members AS own_membership
      JOIN public.members AS shared_membership
        ON shared_membership.collection_id = own_membership.collection_id
      WHERE own_membership.user_id = auth.uid()
        AND shared_membership.user_id = p_user_id
    );
$function$;

REVOKE ALL ON FUNCTION public.can_view_user_avatar(uuid) FROM public;
GRANT EXECUTE ON FUNCTION public.can_view_user_avatar(uuid) TO authenticated;

DROP POLICY IF EXISTS "users can read own and group profiles" ON public.user_profiles;
CREATE POLICY "users can read own and group profiles"
  ON public.user_profiles
  FOR SELECT
  TO authenticated
  USING (public.can_view_user_avatar(user_id));

DROP POLICY IF EXISTS "users can create own profile" ON public.user_profiles;
CREATE POLICY "users can create own profile"
  ON public.user_profiles
  FOR INSERT
  TO authenticated
  WITH CHECK (user_id = auth.uid());

DROP POLICY IF EXISTS "users can update own profile" ON public.user_profiles;
CREATE POLICY "users can update own profile"
  ON public.user_profiles
  FOR UPDATE
  TO authenticated
  USING (user_id = auth.uid())
  WITH CHECK (user_id = auth.uid());

DROP POLICY IF EXISTS "users can delete own profile" ON public.user_profiles;
CREATE POLICY "users can delete own profile"
  ON public.user_profiles
  FOR DELETE
  TO authenticated
  USING (user_id = auth.uid());

GRANT SELECT, INSERT, UPDATE, DELETE ON public.user_profiles TO authenticated;

-- Private bucket: signed URLs are created only after group membership is checked.
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES ('avatars', 'avatars', false, 1048576, ARRAY['image/jpeg', 'image/png', 'image/webp'])
ON CONFLICT (id) DO UPDATE
SET public = false,
    file_size_limit = 1048576,
    allowed_mime_types = ARRAY['image/jpeg', 'image/png', 'image/webp'];

DROP POLICY IF EXISTS "group members can read profile avatars" ON storage.objects;
CREATE POLICY "group members can read profile avatars"
  ON storage.objects
  FOR SELECT
  TO authenticated
  USING (
    bucket_id = 'avatars'
    AND EXISTS (
      SELECT 1
      FROM public.user_profiles AS profile
      WHERE profile.avatar_path = storage.objects.name
        AND public.can_view_user_avatar(profile.user_id)
    )
  );

DROP POLICY IF EXISTS "users can upload own profile avatar" ON storage.objects;
CREATE POLICY "users can upload own profile avatar"
  ON storage.objects
  FOR INSERT
  TO authenticated
  WITH CHECK (
    bucket_id = 'avatars'
    AND (storage.foldername(name))[1] = auth.uid()::text
  );

DROP POLICY IF EXISTS "users can replace own profile avatar" ON storage.objects;
CREATE POLICY "users can replace own profile avatar"
  ON storage.objects
  FOR UPDATE
  TO authenticated
  USING (
    bucket_id = 'avatars'
    AND (storage.foldername(name))[1] = auth.uid()::text
  )
  WITH CHECK (
    bucket_id = 'avatars'
    AND (storage.foldername(name))[1] = auth.uid()::text
  );

DROP POLICY IF EXISTS "users can delete own profile avatar" ON storage.objects;
CREATE POLICY "users can delete own profile avatar"
  ON storage.objects
  FOR DELETE
  TO authenticated
  USING (
    bucket_id = 'avatars'
    AND (storage.foldername(name))[1] = auth.uid()::text
  );

-- This function returns no personal data. A daily Vercel schedule uses it
-- to make a small, real database request and reduce the risk of Free auto-pause.
CREATE OR REPLACE FUNCTION public.mzs_keepalive()
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
BEGIN
  PERFORM 1 FROM public.collections LIMIT 1;
  RETURN 'ok';
END;
$function$;

REVOKE ALL ON FUNCTION public.mzs_keepalive() FROM public;
GRANT EXECUTE ON FUNCTION public.mzs_keepalive() TO anon, authenticated;

DO $publication$
BEGIN
  BEGIN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.user_profiles;
  EXCEPTION WHEN duplicate_object OR undefined_object THEN NULL;
  END;
END;
$publication$;

-- migrate-v11.sql

-- МЗС v11: stable identity colors for accounts and average colors for groups.
-- Run once after migrate-v10.sql. Existing data and avatar objects are preserved.



ALTER TABLE public.user_profiles
  ADD COLUMN IF NOT EXISTS color_hex text;

CREATE OR REPLACE FUNCTION public.mzs_default_member_color(p_user_id uuid)
RETURNS text
LANGUAGE plpgsql
IMMUTABLE
AS $function$
DECLARE
  palette text[] := ARRAY[
    '#E59A7A', '#73B5A5', '#8EA3E3', '#B48BCB', '#D6AF62',
    '#69AFC7', '#D786A0', '#9EB96F', '#C18D79', '#8299AA'
  ];
  palette_index integer;
BEGIN
  palette_index := mod(hashtext(p_user_id::text)::bigint + 2147483648, array_length(palette, 1))::integer + 1;
  RETURN palette[palette_index];
END;
$function$;

-- Give every existing account a stable color, without changing colors already set.
INSERT INTO public.user_profiles (user_id, color_hex)
SELECT id, public.mzs_default_member_color(id)
FROM auth.users
ON CONFLICT (user_id) DO UPDATE
SET color_hex = COALESCE(public.user_profiles.color_hex, EXCLUDED.color_hex);

CREATE OR REPLACE FUNCTION public.mzs_create_user_profile()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
BEGIN
  INSERT INTO public.user_profiles (user_id, color_hex)
  VALUES (NEW.id, public.mzs_default_member_color(NEW.id))
  ON CONFLICT (user_id) DO NOTHING;
  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION public.mzs_create_user_profile() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.mzs_default_member_color(uuid) FROM PUBLIC;

DROP TRIGGER IF EXISTS on_auth_user_created_mzs_profile ON auth.users;
CREATE TRIGGER on_auth_user_created_mzs_profile
  AFTER INSERT ON auth.users
  FOR EACH ROW
  EXECUTE FUNCTION public.mzs_create_user_profile();

-- migrate-v12.sql

-- МЗС v12: персональные сохранения маков и история активности.
-- Выполнить один раз после migrate-v11.sql в SQL Editor Supabase.
-- Существующие посещения, оценки и адреса сохраняются.



CREATE TABLE IF NOT EXISTS public.collection_place_saves (
  collection_id uuid NOT NULL REFERENCES public.collections(id) ON DELETE CASCADE,
  restaurant_id uuid NOT NULL REFERENCES public.restaurant_catalog(id) ON DELETE CASCADE,
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (collection_id, restaurant_id, user_id)
);

CREATE INDEX IF NOT EXISTS collection_place_saves_user_idx
  ON public.collection_place_saves (user_id, restaurant_id);

ALTER TABLE public.collection_place_saves ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "group members can read place saves" ON public.collection_place_saves;
CREATE POLICY "group members can read place saves"
  ON public.collection_place_saves FOR SELECT TO authenticated
  USING (public.is_collection_member(collection_id));

DROP POLICY IF EXISTS "users can save places for themselves" ON public.collection_place_saves;
CREATE POLICY "users can save places for themselves"
  ON public.collection_place_saves FOR INSERT TO authenticated
  WITH CHECK (user_id = auth.uid() AND public.is_collection_member(collection_id));

DROP POLICY IF EXISTS "users can remove their own place saves" ON public.collection_place_saves;
CREATE POLICY "users can remove their own place saves"
  ON public.collection_place_saves FOR DELETE TO authenticated
  USING (user_id = auth.uid() AND public.is_collection_member(collection_id));

GRANT SELECT, INSERT, DELETE ON public.collection_place_saves TO authenticated;

CREATE OR REPLACE FUNCTION public.mzs_sync_place_save_to_group()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
BEGIN
  INSERT INTO public.collection_places(collection_id, restaurant_id, added_by)
  VALUES (NEW.collection_id, NEW.restaurant_id, NEW.user_id)
  ON CONFLICT (collection_id, restaurant_id) DO NOTHING;
  RETURN NEW;
END;
$function$;

CREATE OR REPLACE FUNCTION public.mzs_cleanup_place_link_after_unsave()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.collection_place_saves AS saved
    WHERE saved.collection_id = OLD.collection_id
      AND saved.restaurant_id = OLD.restaurant_id
  ) THEN
    DELETE FROM public.collection_places
    WHERE collection_id = OLD.collection_id
      AND restaurant_id = OLD.restaurant_id;
  END IF;
  RETURN OLD;
END;
$function$;

CREATE OR REPLACE FUNCTION public.mzs_save_legacy_group_place()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
BEGIN
  IF NEW.added_by IS NOT NULL AND EXISTS (
    SELECT 1 FROM public.members
    WHERE collection_id = NEW.collection_id AND user_id = NEW.added_by
  ) THEN
    INSERT INTO public.collection_place_saves(collection_id, restaurant_id, user_id)
    VALUES (NEW.collection_id, NEW.restaurant_id, NEW.added_by)
    ON CONFLICT DO NOTHING;
  END IF;
  RETURN NEW;
END;
$function$;

CREATE OR REPLACE FUNCTION public.mzs_copy_saved_places_to_new_member()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
BEGIN
  INSERT INTO public.collection_place_saves(collection_id, restaurant_id, user_id)
  SELECT NEW.collection_id, saved.restaurant_id, NEW.user_id
  FROM (
    SELECT DISTINCT restaurant_id
    FROM public.collection_place_saves
    WHERE user_id = NEW.user_id AND collection_id <> NEW.collection_id
  ) AS saved
  ON CONFLICT DO NOTHING;
  RETURN NEW;
END;
$function$;

CREATE OR REPLACE FUNCTION public.mzs_remove_member_place_saves()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
BEGIN
  DELETE FROM public.collection_place_saves
  WHERE collection_id = OLD.collection_id AND user_id = OLD.user_id;
  RETURN OLD;
END;
$function$;

DROP TRIGGER IF EXISTS on_collection_place_save_added ON public.collection_place_saves;
CREATE TRIGGER on_collection_place_save_added
  AFTER INSERT ON public.collection_place_saves
  FOR EACH ROW EXECUTE FUNCTION public.mzs_sync_place_save_to_group();

DROP TRIGGER IF EXISTS on_collection_place_save_removed ON public.collection_place_saves;
CREATE TRIGGER on_collection_place_save_removed
  AFTER DELETE ON public.collection_place_saves
  FOR EACH ROW EXECUTE FUNCTION public.mzs_cleanup_place_link_after_unsave();

DROP TRIGGER IF EXISTS on_collection_place_created_save_owner ON public.collection_places;
CREATE TRIGGER on_collection_place_created_save_owner
  AFTER INSERT ON public.collection_places
  FOR EACH ROW EXECUTE FUNCTION public.mzs_save_legacy_group_place();

DROP TRIGGER IF EXISTS on_member_created_copy_saved_places ON public.members;
CREATE TRIGGER on_member_created_copy_saved_places
  AFTER INSERT ON public.members
  FOR EACH ROW EXECUTE FUNCTION public.mzs_copy_saved_places_to_new_member();

DROP TRIGGER IF EXISTS on_member_deleted_remove_place_saves ON public.members;
CREATE TRIGGER on_member_deleted_remove_place_saves
  AFTER DELETE ON public.members
  FOR EACH ROW EXECUTE FUNCTION public.mzs_remove_member_place_saves();

REVOKE ALL ON FUNCTION public.mzs_sync_place_save_to_group() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.mzs_cleanup_place_link_after_unsave() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.mzs_save_legacy_group_place() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.mzs_copy_saved_places_to_new_member() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.mzs_remove_member_place_saves() FROM PUBLIC;

-- Backfill existing owners but do not restore places they had explicitly hidden.
INSERT INTO public.collection_place_saves(collection_id, restaurant_id, user_id)
SELECT place.collection_id, place.restaurant_id, place.added_by
FROM public.collection_places AS place
JOIN public.members AS member
  ON member.collection_id = place.collection_id AND member.user_id = place.added_by
WHERE NOT EXISTS (
  SELECT 1 FROM public.place_exclusions AS exclusion
  WHERE exclusion.user_id = place.added_by AND exclusion.restaurant_id = place.restaurant_id
)
ON CONFLICT DO NOTHING;

-- A participant who has a personal visit/rating had also kept that Mac.
INSERT INTO public.collection_place_saves(collection_id, restaurant_id, user_id)
SELECT DISTINCT place.collection_id, place.restaurant_id, member.user_id
FROM public.collection_places AS place
JOIN public.members AS member ON member.collection_id = place.collection_id
JOIN public.place_visits AS visit
  ON visit.restaurant_id = place.restaurant_id AND visit.user_id = member.user_id
WHERE NOT EXISTS (
  SELECT 1 FROM public.place_exclusions AS exclusion
  WHERE exclusion.user_id = member.user_id AND exclusion.restaurant_id = place.restaurant_id
)
ON CONFLICT DO NOTHING;

INSERT INTO public.collection_place_saves(collection_id, restaurant_id, user_id)
SELECT DISTINCT place.collection_id, place.restaurant_id, member.user_id
FROM public.collection_places AS place
JOIN public.members AS member ON member.collection_id = place.collection_id
JOIN public.place_ratings AS rating
  ON rating.restaurant_id = place.restaurant_id AND rating.user_id = member.user_id
WHERE NOT EXISTS (
  SELECT 1 FROM public.place_exclusions AS exclusion
  WHERE exclusion.user_id = member.user_id AND exclusion.restaurant_id = place.restaurant_id
)
ON CONFLICT DO NOTHING;

-- Do not keep a group link that has no participant save after the migration.
DELETE FROM public.collection_places AS place
WHERE NOT EXISTS (
  SELECT 1 FROM public.collection_place_saves AS saved
  WHERE saved.collection_id = place.collection_id
    AND saved.restaurant_id = place.restaurant_id
);

CREATE TABLE IF NOT EXISTS public.collection_activity (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  collection_id uuid NOT NULL REFERENCES public.collections(id) ON DELETE CASCADE,
  actor_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  event_type text NOT NULL CHECK (event_type IN ('place_added','place_removed','impression_saved','place_updated')),
  restaurant_id uuid REFERENCES public.restaurant_catalog(id) ON DELETE SET NULL,
  place_name text NOT NULL DEFAULT 'Мак',
  location_snapshot text NOT NULL DEFAULT '',
  details jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS collection_activity_group_created_idx
  ON public.collection_activity (collection_id, created_at DESC);

ALTER TABLE public.collection_activity ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "group members can read activity" ON public.collection_activity;
CREATE POLICY "group members can read activity"
  ON public.collection_activity FOR SELECT TO authenticated
  USING (public.is_collection_member(collection_id));

DROP POLICY IF EXISTS "users can add their own group activity" ON public.collection_activity;
CREATE POLICY "users can add their own group activity"
  ON public.collection_activity FOR INSERT TO authenticated
  WITH CHECK (actor_id = auth.uid() AND public.is_collection_member(collection_id));

GRANT SELECT, INSERT ON public.collection_activity TO authenticated;

DO $publication$
BEGIN
  BEGIN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.collection_place_saves;
  EXCEPTION WHEN duplicate_object OR undefined_object THEN NULL;
  END;
  BEGIN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.collection_activity;
  EXCEPTION WHEN duplicate_object OR undefined_object THEN NULL;
  END;
END;
$publication$;

-- migrate-v13.sql

-- МЗС v13: общий чат группы.
-- Выполнить один раз после migrate-v12.sql в SQL Editor Supabase.
-- История сообщений доступна только участникам соответствующей группы.



CREATE TABLE IF NOT EXISTS public.group_messages (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  collection_id uuid NOT NULL REFERENCES public.collections(id) ON DELETE CASCADE,
  sender_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  body text NOT NULL CHECK (char_length(btrim(body)) BETWEEN 1 AND 2000),
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS group_messages_group_created_idx
  ON public.group_messages (collection_id, created_at);

ALTER TABLE public.group_messages ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "group members can read chat messages" ON public.group_messages;
CREATE POLICY "group members can read chat messages"
  ON public.group_messages
  FOR SELECT
  TO authenticated
  USING (public.is_collection_member(collection_id));

DROP POLICY IF EXISTS "group members can send chat messages" ON public.group_messages;
CREATE POLICY "group members can send chat messages"
  ON public.group_messages
  FOR INSERT
  TO authenticated
  WITH CHECK (
    sender_id = auth.uid()
    AND public.is_collection_member(collection_id)
    AND char_length(btrim(body)) BETWEEN 1 AND 2000
  );

GRANT SELECT, INSERT ON public.group_messages TO authenticated;

DO $publication$
BEGIN
  BEGIN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.group_messages;
  EXCEPTION WHEN duplicate_object OR undefined_object THEN NULL;
  END;
END;
$publication$;

-- migrate-v14.sql

-- МЗС v14: личные сообщения между участниками групп пользователя.
-- Выполнить один раз после migrate-v13.sql в SQL Editor Supabase.



CREATE TABLE IF NOT EXISTS public.direct_messages (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  sender_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  recipient_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  body text NOT NULL CHECK (char_length(btrim(body)) BETWEEN 1 AND 2000),
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT direct_messages_not_self CHECK (sender_id <> recipient_id)
);

CREATE INDEX IF NOT EXISTS direct_messages_sender_created_idx
  ON public.direct_messages (sender_id, created_at);
CREATE INDEX IF NOT EXISTS direct_messages_recipient_created_idx
  ON public.direct_messages (recipient_id, created_at);

ALTER TABLE public.direct_messages ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "participants can read their direct messages" ON public.direct_messages;
CREATE POLICY "participants can read their direct messages"
  ON public.direct_messages FOR SELECT TO authenticated
  USING (sender_id = auth.uid() OR recipient_id = auth.uid());

DROP POLICY IF EXISTS "group peers can send direct messages" ON public.direct_messages;
CREATE POLICY "group peers can send direct messages"
  ON public.direct_messages FOR INSERT TO authenticated
  WITH CHECK (
    sender_id = auth.uid()
    AND recipient_id <> auth.uid()
    AND EXISTS (
      SELECT 1
      FROM public.members AS mine
      JOIN public.members AS peer ON peer.collection_id = mine.collection_id
      WHERE mine.user_id = auth.uid()
        AND peer.user_id = direct_messages.recipient_id
        AND public.is_collection_member(mine.collection_id)
    )
  );

GRANT SELECT, INSERT ON public.direct_messages TO authenticated;

DO $publication$
BEGIN
  BEGIN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.direct_messages;
  EXCEPTION WHEN duplicate_object OR undefined_object THEN NULL;
  END;
END;
$publication$;





-- Collection-local copy on edit: only this collection is relinked, while all
-- members' visits, ratings and personal saves are copied transactionally.
CREATE OR REPLACE FUNCTION public.fork_collection_place(
  p_collection_id uuid,
  p_restaurant_id uuid,
  p_place jsonb,
  p_custom_name text DEFAULT 'Мак'
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_new_id uuid := gen_random_uuid();
  v_source text;
  v_source_id text;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Нужно войти в аккаунт';
  END IF;

  IF NOT public.is_collection_member(p_collection_id) THEN
    RAISE EXCEPTION 'Нет доступа к этой группе';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.collection_places cp
    WHERE cp.collection_id = p_collection_id
      AND cp.restaurant_id = p_restaurant_id
  ) THEN
    RAISE EXCEPTION 'Мак не найден в выбранной группе';
  END IF;

  IF p_place IS NULL OR jsonb_typeof(p_place) <> 'object' THEN
    RAISE EXCEPTION 'Некорректные данные мака';
  END IF;

  v_source := coalesce(nullif(p_place->>'source', ''), 'manual');
  v_source_id := coalesce(nullif(p_place->>'source_id', ''), 'fork')
    || ':group-copy:' || p_collection_id::text || ':' || gen_random_uuid()::text;

  INSERT INTO public.restaurant_catalog (
    id, source, source_id, name, city, region, address, lat, lng, note,
    osm_type, osm_id, metadata, created_at, updated_at
  ) VALUES (
    v_new_id,
    v_source,
    v_source_id,
    coalesce(nullif(trim(p_place->>'name'), ''), 'Вкусно — и точка'),
    coalesce(p_place->>'city', ''),
    coalesce(p_place->>'region', ''),
    coalesce(p_place->>'address', ''),
    nullif(p_place->>'lat', '')::double precision,
    nullif(p_place->>'lng', '')::double precision,
    coalesce(p_place->>'note', ''),
    nullif(p_place->>'osm_type', ''),
    nullif(p_place->>'osm_id', '')::bigint,
    coalesce(p_place->'metadata', '{}'::jsonb),
    now(), now()
  );

  INSERT INTO public.place_visits (restaurant_id, user_id, visited_on, note, created_at)
  SELECT v_new_id, pv.user_id, pv.visited_on, coalesce(pv.note, ''), pv.created_at
  FROM public.place_visits pv
  JOIN public.members gm
    ON gm.collection_id = p_collection_id
   AND gm.user_id = pv.user_id
  WHERE pv.restaurant_id = p_restaurant_id
  ON CONFLICT (restaurant_id, user_id) DO NOTHING;

  INSERT INTO public.place_ratings (restaurant_id, user_id, room, location, food, vibe, updated_at)
  SELECT v_new_id, pr.user_id, pr.room, pr.location, pr.food, pr.vibe, pr.updated_at
  FROM public.place_ratings pr
  JOIN public.members gm
    ON gm.collection_id = p_collection_id
   AND gm.user_id = pr.user_id
  WHERE pr.restaurant_id = p_restaurant_id
  ON CONFLICT (restaurant_id, user_id) DO NOTHING;

  INSERT INTO public.collection_place_saves (collection_id, restaurant_id, user_id, created_at)
  SELECT cps.collection_id, v_new_id, cps.user_id, cps.created_at
  FROM public.collection_place_saves cps
  WHERE cps.collection_id = p_collection_id
    AND cps.restaurant_id = p_restaurant_id
  ON CONFLICT (collection_id, restaurant_id, user_id) DO NOTHING;

  UPDATE public.collection_places
  SET restaurant_id = v_new_id,
      custom_name = coalesce(nullif(trim(p_custom_name), ''), 'Мак')
  WHERE collection_id = p_collection_id
    AND restaurant_id = p_restaurant_id;

  RETURN v_new_id;
END;
$function$;

REVOKE ALL ON FUNCTION public.fork_collection_place(uuid, uuid, jsonb, text) FROM public;
GRANT EXECUTE ON FUNCTION public.fork_collection_place(uuid, uuid, jsonb, text) TO authenticated;

-- migrate-v15.sql

-- МЗС v15: отключить копирование мака при редактировании.
-- Координаты и адрес существующего мака больше не меняются из интерфейса.
-- Выполнить один раз после migrate-v14.sql в SQL Editor Supabase.

DROP FUNCTION IF EXISTS public.fork_collection_place(uuid, uuid, jsonb, text);

-- migrate-v16.sql

-- МЗС v16: fix avatar Storage upsert permissions and allow changing the display name.
-- Run once after migrate-v15.sql (and after v10/v11 if those migrations are still missing).



-- Storage upsert requires SELECT as well as INSERT and UPDATE.
DROP POLICY IF EXISTS "users can read own profile avatar objects" ON storage.objects;
CREATE POLICY "users can read own profile avatar objects"
  ON storage.objects
  FOR SELECT
  TO authenticated
  USING (
    bucket_id = 'avatars'
    AND (storage.foldername(name))[1] = auth.uid()::text
  );

DROP POLICY IF EXISTS "users can upload own profile avatar" ON storage.objects;
CREATE POLICY "users can upload own profile avatar"
  ON storage.objects
  FOR INSERT
  TO authenticated
  WITH CHECK (
    bucket_id = 'avatars'
    AND (storage.foldername(name))[1] = auth.uid()::text
  );

DROP POLICY IF EXISTS "users can replace own profile avatar" ON storage.objects;
CREATE POLICY "users can replace own profile avatar"
  ON storage.objects
  FOR UPDATE
  TO authenticated
  USING (
    bucket_id = 'avatars'
    AND (storage.foldername(name))[1] = auth.uid()::text
  )
  WITH CHECK (
    bucket_id = 'avatars'
    AND (storage.foldername(name))[1] = auth.uid()::text
  );

DROP POLICY IF EXISTS "users can delete own profile avatar" ON storage.objects;
CREATE POLICY "users can delete own profile avatar"
  ON storage.objects
  FOR DELETE
  TO authenticated
  USING (
    bucket_id = 'avatars'
    AND (storage.foldername(name))[1] = auth.uid()::text
  );

-- Keep the profile row writable by its owner (including accounts created before v11).
DROP POLICY IF EXISTS "users can create own profile" ON public.user_profiles;
CREATE POLICY "users can create own profile"
  ON public.user_profiles
  FOR INSERT
  TO authenticated
  WITH CHECK (user_id = auth.uid());

DROP POLICY IF EXISTS "users can update own profile" ON public.user_profiles;
CREATE POLICY "users can update own profile"
  ON public.user_profiles
  FOR UPDATE
  TO authenticated
  USING (user_id = auth.uid())
  WITH CHECK (user_id = auth.uid());

CREATE OR REPLACE FUNCTION public.update_my_display_name(p_display_name text)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_name text := btrim(regexp_replace(coalesce(p_display_name, ''), '\s+', ' ', 'g'));
  v_updated integer;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;
  IF v_name = '' THEN
    RAISE EXCEPTION 'Display name cannot be empty';
  END IF;
  IF char_length(v_name) > 24 THEN
    RAISE EXCEPTION 'Display name must be 24 characters or fewer';
  END IF;

  UPDATE public.members
  SET display_name = v_name
  WHERE user_id = auth.uid();

  GET DIAGNOSTICS v_updated = ROW_COUNT;
  RETURN v_updated;
END;
$function$;

REVOKE ALL ON FUNCTION public.update_my_display_name(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.update_my_display_name(text) TO authenticated;

-- migrate-v17.sql

-- МЗС v17: account-wide display names and reliable profile-avatar map markers.
-- Run once after migrate-v16.sql. No group/place/visit data is deleted.



ALTER TABLE public.user_profiles
  ADD COLUMN IF NOT EXISTS display_name text;

-- Backfill each account's canonical name from its most recently joined group.
UPDATE public.user_profiles AS profile
SET display_name = COALESCE(
  NULLIF(BTRIM(profile.display_name), ''),
  NULLIF(BTRIM(auth_user.raw_user_meta_data->>'display_name'), ''),
  NULLIF((
    SELECT member.display_name
    FROM public.members AS member
    WHERE member.user_id = profile.user_id
    ORDER BY member.joined_at DESC NULLS LAST
    LIMIT 1
  ), ''),
  NULLIF(split_part(auth_user.email, '@', 1), '')
)
FROM auth.users AS auth_user
WHERE auth_user.id = profile.user_id
  AND NULLIF(BTRIM(profile.display_name), '') IS NULL;

-- New registrations store the account name from auth user metadata exactly once.
CREATE OR REPLACE FUNCTION public.mzs_create_user_profile()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
BEGIN
  INSERT INTO public.user_profiles (user_id, color_hex, display_name)
  VALUES (
    NEW.id,
    public.mzs_default_member_color(NEW.id),
    NULLIF(BTRIM(NEW.raw_user_meta_data->>'display_name'), '')
  )
  ON CONFLICT (user_id) DO UPDATE
  SET display_name = COALESCE(
    NULLIF(public.user_profiles.display_name, ''),
    EXCLUDED.display_name
  );
  RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS on_auth_user_created_mzs_profile ON auth.users;
CREATE TRIGGER on_auth_user_created_mzs_profile
  AFTER INSERT ON auth.users
  FOR EACH ROW
  EXECUTE FUNCTION public.mzs_create_user_profile();

-- Update both the canonical profile and legacy group copies for old screens/RPCs.
CREATE OR REPLACE FUNCTION public.update_my_display_name(p_display_name text)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_name text := btrim(regexp_replace(coalesce(p_display_name, ''), '\s+', ' ', 'g'));
  v_updated integer;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;
  IF v_name = '' THEN
    RAISE EXCEPTION 'Display name cannot be empty';
  END IF;
  IF char_length(v_name) > 24 THEN
    RAISE EXCEPTION 'Display name must be 24 characters or fewer';
  END IF;

  INSERT INTO public.user_profiles (user_id, display_name)
  VALUES (auth.uid(), v_name)
  ON CONFLICT (user_id) DO UPDATE SET display_name = EXCLUDED.display_name;

  UPDATE public.members
  SET display_name = v_name
  WHERE user_id = auth.uid();

  GET DIAGNOSTICS v_updated = ROW_COUNT;
  RETURN v_updated;
END;
$function$;

REVOKE ALL ON FUNCTION public.update_my_display_name(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.update_my_display_name(text) TO authenticated;

-- migrate-v18.sql

-- МЗС v18: подписки Web Push для отдельных устройств.
-- Выполнить один раз после migrate-v17.sql в Supabase SQL Editor.
-- Таблица закрыта RLS; доступ к ней есть только у серверной функции с service role.



create table if not exists public.push_subscriptions (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  endpoint text not null unique,
  subscription jsonb not null,
  created_at timestamptz not null default now()
);

create index if not exists push_subscriptions_user_idx
  on public.push_subscriptions(user_id);

alter table public.push_subscriptions enable row level security;
revoke all on public.push_subscriptions from anon, authenticated;
grant all on public.push_subscriptions to service_role;

-- migrate-v19.sql

-- МЗС v19: независимые настройки Web Push для сообщений и истории активности.
-- Выполнить один раз после migrate-v18.sql в Supabase SQL Editor.



alter table public.push_subscriptions
  add column if not exists messages_enabled boolean not null default true,
  add column if not exists activity_enabled boolean not null default false;

-- migrate-v20.sql

-- МЗС v20: ответы, карточки маков, редактирование и мягкое удаление сообщений.
-- Выполнить один раз после migrate-v19.sql в Supabase SQL Editor.
-- Старые сообщения сохраняются; новые поля получают безопасные значения по умолчанию.



ALTER TABLE public.group_messages
  ADD COLUMN IF NOT EXISTS reply_to_id uuid,
  ADD COLUMN IF NOT EXISTS message_type text NOT NULL DEFAULT 'text',
  ADD COLUMN IF NOT EXISTS shared_place_id uuid,
  ADD COLUMN IF NOT EXISTS shared_place_name text,
  ADD COLUMN IF NOT EXISTS shared_place_location text,
  ADD COLUMN IF NOT EXISTS edited_at timestamptz,
  ADD COLUMN IF NOT EXISTS deleted_at timestamptz;

ALTER TABLE public.direct_messages
  ADD COLUMN IF NOT EXISTS reply_to_id uuid,
  ADD COLUMN IF NOT EXISTS message_type text NOT NULL DEFAULT 'text',
  ADD COLUMN IF NOT EXISTS shared_place_id uuid,
  ADD COLUMN IF NOT EXISTS shared_place_name text,
  ADD COLUMN IF NOT EXISTS shared_place_location text,
  ADD COLUMN IF NOT EXISTS edited_at timestamptz,
  ADD COLUMN IF NOT EXISTS deleted_at timestamptz;

DO $constraints$
BEGIN
  BEGIN
    ALTER TABLE public.group_messages
      ADD CONSTRAINT group_messages_reply_fk
      FOREIGN KEY (reply_to_id) REFERENCES public.group_messages(id) ON DELETE SET NULL;
  EXCEPTION WHEN duplicate_object THEN NULL;
  END;
  BEGIN
    ALTER TABLE public.direct_messages
      ADD CONSTRAINT direct_messages_reply_fk
      FOREIGN KEY (reply_to_id) REFERENCES public.direct_messages(id) ON DELETE SET NULL;
  EXCEPTION WHEN duplicate_object THEN NULL;
  END;
  BEGIN
    ALTER TABLE public.group_messages
      ADD CONSTRAINT group_messages_message_type_check
      CHECK (message_type IN ('text', 'place'));
  EXCEPTION WHEN duplicate_object THEN NULL;
  END;
  BEGIN
    ALTER TABLE public.direct_messages
      ADD CONSTRAINT direct_messages_message_type_check
      CHECK (message_type IN ('text', 'place'));
  EXCEPTION WHEN duplicate_object THEN NULL;
  END;
  BEGIN
    ALTER TABLE public.group_messages
      ADD CONSTRAINT group_messages_shared_place_fk
      FOREIGN KEY (shared_place_id) REFERENCES public.restaurant_catalog(id) ON DELETE SET NULL;
  EXCEPTION WHEN duplicate_object THEN NULL;
  END;
  BEGIN
    ALTER TABLE public.direct_messages
      ADD CONSTRAINT direct_messages_shared_place_fk
      FOREIGN KEY (shared_place_id) REFERENCES public.restaurant_catalog(id) ON DELETE SET NULL;
  EXCEPTION WHEN duplicate_object THEN NULL;
  END;
END;
$constraints$;

CREATE INDEX IF NOT EXISTS group_messages_reply_idx ON public.group_messages(reply_to_id);
CREATE INDEX IF NOT EXISTS direct_messages_reply_idx ON public.direct_messages(reply_to_id);

DROP POLICY IF EXISTS "group members can edit own chat messages" ON public.group_messages;
CREATE POLICY "group members can edit own chat messages"
  ON public.group_messages FOR UPDATE TO authenticated
  USING (sender_id = auth.uid() AND public.is_collection_member(collection_id))
  WITH CHECK (sender_id = auth.uid() AND public.is_collection_member(collection_id));

DROP POLICY IF EXISTS "participants can edit own direct messages" ON public.direct_messages;
CREATE POLICY "participants can edit own direct messages"
  ON public.direct_messages FOR UPDATE TO authenticated
  USING (sender_id = auth.uid())
  WITH CHECK (sender_id = auth.uid());

GRANT UPDATE ON public.group_messages TO authenticated;
GRANT UPDATE ON public.direct_messages TO authenticated;

ALTER TABLE public.group_messages REPLICA IDENTITY FULL;
ALTER TABLE public.direct_messages REPLICA IDENTITY FULL;

-- migrate-v21.sql

-- МЗС v21: индивидуальные отметки прочтения для групповых и личных диалогов.
-- Выполнить один раз после migrate-v20.sql в Supabase SQL Editor.
-- До даты миграции существующая история считается прочитанной, чтобы не создавать ложный backlog.



CREATE TABLE IF NOT EXISTS public.chat_read_states (
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  conversation_key text NOT NULL CHECK (char_length(conversation_key) BETWEEN 1 AND 80),
  last_read_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (user_id, conversation_key),
  CONSTRAINT chat_read_states_key_format
    CHECK (conversation_key ~ '^(group|direct):[0-9a-f-]{36}$')
);

ALTER TABLE public.chat_read_states ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "users can read own chat read state" ON public.chat_read_states;
CREATE POLICY "users can read own chat read state"
  ON public.chat_read_states FOR SELECT TO authenticated
  USING (user_id = auth.uid());

DROP POLICY IF EXISTS "users can create own chat read state" ON public.chat_read_states;
CREATE POLICY "users can create own chat read state"
  ON public.chat_read_states FOR INSERT TO authenticated
  WITH CHECK (user_id = auth.uid());

DROP POLICY IF EXISTS "users can update own chat read state" ON public.chat_read_states;
CREATE POLICY "users can update own chat read state"
  ON public.chat_read_states FOR UPDATE TO authenticated
  USING (user_id = auth.uid())
  WITH CHECK (user_id = auth.uid());

GRANT SELECT, INSERT, UPDATE ON public.chat_read_states TO authenticated;

-- Existing group histories are not suddenly treated as unread after migration.
INSERT INTO public.chat_read_states (user_id, conversation_key, last_read_at)
SELECT DISTINCT members.user_id, 'group:' || members.collection_id::text, now()
FROM public.members AS members
ON CONFLICT (user_id, conversation_key) DO NOTHING;

-- Existing direct conversations get a separate read cursor in each direction.
WITH direct_pairs AS (
  SELECT sender_id AS user_id, recipient_id AS peer_user_id FROM public.direct_messages
  UNION
  SELECT recipient_id AS user_id, sender_id AS peer_user_id FROM public.direct_messages
)
INSERT INTO public.chat_read_states (user_id, conversation_key, last_read_at)
SELECT DISTINCT direct_pairs.user_id, 'direct:' || direct_pairs.peer_user_id::text, now()
FROM direct_pairs
ON CONFLICT (user_id, conversation_key) DO NOTHING;

CREATE OR REPLACE FUNCTION public.mark_chat_read(p_conversation_key text)
RETURNS timestamptz
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_user_id uuid := auth.uid();
  v_last_read_at timestamptz := now();
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;
  IF p_conversation_key IS NULL OR p_conversation_key !~ '^(group|direct):[0-9a-f-]{36}$' THEN
    RAISE EXCEPTION 'Invalid conversation key';
  END IF;

  INSERT INTO public.chat_read_states (user_id, conversation_key, last_read_at)
  VALUES (v_user_id, p_conversation_key, v_last_read_at)
  ON CONFLICT (user_id, conversation_key)
  DO UPDATE SET last_read_at = GREATEST(public.chat_read_states.last_read_at, EXCLUDED.last_read_at)
  RETURNING last_read_at INTO v_last_read_at;

  RETURN v_last_read_at;
END;
$function$;

REVOKE ALL ON FUNCTION public.mark_chat_read(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.mark_chat_read(text) TO authenticated;

-- migrate-v22.sql

-- МЗС v22: точный курсор прочтения чата.
-- Выполнить один раз после migrate-v21.sql в Supabase SQL Editor.



ALTER TABLE public.chat_read_states
  ADD COLUMN IF NOT EXISTS read_cursor_version smallint NOT NULL DEFAULT 2;

CREATE OR REPLACE FUNCTION public.mark_chat_read_through(
  p_conversation_key text,
  p_read_through_at timestamptz
)
RETURNS timestamptz
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_user_id uuid := auth.uid();
  v_read_through_at timestamptz;
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;
  IF p_conversation_key IS NULL OR p_conversation_key !~ '^(group|direct):[0-9a-f-]{36}$' THEN
    RAISE EXCEPTION 'Invalid conversation key';
  END IF;
  IF p_read_through_at IS NULL THEN
    RAISE EXCEPTION 'Read cursor timestamp is required';
  END IF;

  v_read_through_at := LEAST(p_read_through_at, clock_timestamp());

  INSERT INTO public.chat_read_states (
    user_id, conversation_key, last_read_at, read_cursor_version
  )
  VALUES (v_user_id, p_conversation_key, v_read_through_at, 2)
  ON CONFLICT (user_id, conversation_key)
  DO UPDATE SET
    last_read_at = GREATEST(public.chat_read_states.last_read_at, EXCLUDED.last_read_at),
    read_cursor_version = 2
  RETURNING last_read_at INTO v_read_through_at;

  RETURN v_read_through_at;
END;
$function$;

REVOKE ALL ON FUNCTION public.mark_chat_read_through(text, timestamptz) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.mark_chat_read_through(text, timestamptz) TO authenticated;

-- migrate-v23.sql

-- МЗС v23: одна персональная WebP-фотография на пользователя и мак.
-- Выполнить один раз после migrate-v22.sql в Supabase SQL Editor.
-- Storage отклоняет оригиналы и любые файлы больше 12 КБ.



CREATE TABLE IF NOT EXISTS public.place_card_images (
  restaurant_id uuid NOT NULL REFERENCES public.restaurant_catalog(id) ON DELETE CASCADE,
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  storage_path text NOT NULL UNIQUE,
  byte_size integer NOT NULL CHECK (byte_size BETWEEN 1 AND 12288),
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (restaurant_id, user_id),
  CONSTRAINT place_card_images_fixed_path
    CHECK (storage_path = restaurant_id::text || '/' || user_id::text || '.webp')
);

CREATE INDEX IF NOT EXISTS place_card_images_user_idx ON public.place_card_images (user_id, restaurant_id);
ALTER TABLE public.place_card_images ENABLE ROW LEVEL SECURITY;

CREATE OR REPLACE FUNCTION public.can_view_place_card_image(p_restaurant_id uuid, p_owner_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
  SELECT p_owner_id = auth.uid()
    OR EXISTS (
      SELECT 1
      FROM public.members AS viewer
      JOIN public.members AS image_owner
        ON image_owner.collection_id = viewer.collection_id
      JOIN public.collection_places AS shared_place
        ON shared_place.collection_id = viewer.collection_id
       AND shared_place.restaurant_id = p_restaurant_id
      WHERE viewer.user_id = auth.uid()
        AND image_owner.user_id = p_owner_id
    );
$function$;

REVOKE ALL ON FUNCTION public.can_view_place_card_image(uuid, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.can_view_place_card_image(uuid, uuid) TO authenticated;

DROP POLICY IF EXISTS "group members can read place card images" ON public.place_card_images;
CREATE POLICY "group members can read place card images"
  ON public.place_card_images FOR SELECT TO authenticated
  USING (public.can_view_place_card_image(restaurant_id, user_id));

DROP POLICY IF EXISTS "users can add own place card image" ON public.place_card_images;
CREATE POLICY "users can add own place card image"
  ON public.place_card_images FOR INSERT TO authenticated
  WITH CHECK (user_id = auth.uid() AND public.is_restaurant_in_my_groups(restaurant_id));

DROP POLICY IF EXISTS "users can update own place card image" ON public.place_card_images;
CREATE POLICY "users can update own place card image"
  ON public.place_card_images FOR UPDATE TO authenticated
  USING (user_id = auth.uid() AND public.is_restaurant_in_my_groups(restaurant_id))
  WITH CHECK (user_id = auth.uid() AND public.is_restaurant_in_my_groups(restaurant_id));

DROP POLICY IF EXISTS "users can delete own place card image" ON public.place_card_images;
CREATE POLICY "users can delete own place card image"
  ON public.place_card_images FOR DELETE TO authenticated
  USING (user_id = auth.uid() AND public.is_restaurant_in_my_groups(restaurant_id));

GRANT SELECT, INSERT, UPDATE, DELETE ON public.place_card_images TO authenticated;

INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES ('place-card-images', 'place-card-images', false, 12288, ARRAY['image/webp'])
ON CONFLICT (id) DO UPDATE SET public=false, file_size_limit=12288, allowed_mime_types=ARRAY['image/webp'];

DROP POLICY IF EXISTS "group members can read place card image files" ON storage.objects;
CREATE POLICY "group members can read place card image files"
  ON storage.objects FOR SELECT TO authenticated
  USING (
    bucket_id = 'place-card-images'
    AND EXISTS (
      SELECT 1 FROM public.place_card_images AS image
      WHERE image.storage_path = storage.objects.name
        AND public.can_view_place_card_image(image.restaurant_id, image.user_id)
    )
  );

DROP POLICY IF EXISTS "users can upload own place card image files" ON storage.objects;
CREATE POLICY "users can upload own place card image files"
  ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (
    bucket_id = 'place-card-images'
    AND EXISTS (
      SELECT 1 FROM public.place_card_images AS image
      WHERE image.storage_path = storage.objects.name
        AND image.user_id = auth.uid()
        AND image.storage_path = image.restaurant_id::text || '/' || auth.uid()::text || '.webp'
        AND public.is_restaurant_in_my_groups(image.restaurant_id)
    )
  );

DROP POLICY IF EXISTS "users can replace own place card image files" ON storage.objects;
CREATE POLICY "users can replace own place card image files"
  ON storage.objects FOR UPDATE TO authenticated
  USING (
    bucket_id = 'place-card-images'
    AND EXISTS (
      SELECT 1 FROM public.place_card_images AS image
      WHERE image.storage_path = storage.objects.name
        AND image.user_id = auth.uid()
        AND public.is_restaurant_in_my_groups(image.restaurant_id)
    )
  )
  WITH CHECK (
    bucket_id = 'place-card-images'
    AND EXISTS (
      SELECT 1 FROM public.place_card_images AS image
      WHERE image.storage_path = storage.objects.name
        AND image.user_id = auth.uid()
        AND public.is_restaurant_in_my_groups(image.restaurant_id)
    )
  );

DROP POLICY IF EXISTS "users can delete own place card image files" ON storage.objects;
CREATE POLICY "users can delete own place card image files"
  ON storage.objects FOR DELETE TO authenticated
  USING (
    bucket_id = 'place-card-images'
    AND EXISTS (
      SELECT 1 FROM public.place_card_images AS image
      WHERE image.storage_path = storage.objects.name
        AND image.user_id = auth.uid()
        AND public.is_restaurant_in_my_groups(image.restaurant_id)
    )
  );

-- migrate-v24.sql

-- МЗС v24: кастомный статус профиля и единое более качественное фото профиля.
-- Выполнить один раз после migrate-v23.sql в Supabase SQL Editor.
-- Данные маков, посещений, оценок и старые аватары не затрагиваются.



ALTER TABLE public.user_profiles
  ADD COLUMN IF NOT EXISTS status_text text NOT NULL DEFAULT '',
  ADD COLUMN IF NOT EXISTS status_emoji text NOT NULL DEFAULT '💬';

-- Profile photo is shared by the avatar and the profile cover, so keep one
-- moderately high-resolution image per account instead of tiny thumbnails.
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES ('avatars', 'avatars', false, 2097152, ARRAY['image/jpeg', 'image/png', 'image/webp'])
ON CONFLICT (id) DO UPDATE
SET public = false,
    file_size_limit = 2097152,
    allowed_mime_types = ARRAY['image/jpeg', 'image/png', 'image/webp'];

-- migrate-v25.sql

-- МЗС v25: отдельная обложка профиля и устойчивые настройки Web Push.
-- Выполнить один раз после migrate-v24.sql в Supabase SQL Editor.
-- Посещения, оценки, личные заметки и уже загруженные аватары не изменяются.



ALTER TABLE public.user_profiles
  ADD COLUMN IF NOT EXISTS cover_path text;

-- Аватары и обложки хранятся в одном приватном bucket разными версиями файлов.
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES ('avatars', 'avatars', false, 4194304, ARRAY['image/jpeg', 'image/png', 'image/webp'])
ON CONFLICT (id) DO UPDATE
SET public = false,
    file_size_limit = 4194304,
    allowed_mime_types = ARRAY['image/jpeg', 'image/png', 'image/webp'];

DROP POLICY IF EXISTS "group members can read profile avatars" ON storage.objects;
CREATE POLICY "group members can read profile avatars"
  ON storage.objects
  FOR SELECT
  TO authenticated
  USING (
    bucket_id = 'avatars'
    AND EXISTS (
      SELECT 1
      FROM public.user_profiles AS profile
      WHERE (profile.avatar_path = storage.objects.name OR profile.cover_path = storage.objects.name)
        AND public.can_view_user_avatar(profile.user_id)
    )
  );

-- Совместимость с проектами, где таблица осталась на структуре migrate-v18.
CREATE TABLE IF NOT EXISTS public.push_subscriptions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  endpoint text NOT NULL UNIQUE,
  subscription jsonb NOT NULL,
  messages_enabled boolean NOT NULL DEFAULT true,
  activity_enabled boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.push_subscriptions
  ADD COLUMN IF NOT EXISTS messages_enabled boolean NOT NULL DEFAULT true,
  ADD COLUMN IF NOT EXISTS activity_enabled boolean NOT NULL DEFAULT false;

CREATE INDEX IF NOT EXISTS push_subscriptions_user_idx
  ON public.push_subscriptions(user_id);

ALTER TABLE public.push_subscriptions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.push_subscriptions FROM anon, authenticated;
GRANT ALL ON public.push_subscriptions TO service_role;

-- migrate-v26.sql

-- МЗС v26: счётчик повторных посещений для личных отметок.
-- Выполнить один раз в Supabase SQL Editor после предыдущих миграций.
-- Старые записи сохраняются и получают значение 1 по умолчанию.


ALTER TABLE public.place_visits
  ADD COLUMN IF NOT EXISTS visit_count integer NOT NULL DEFAULT 1;
ALTER TABLE public.place_visits
  DROP CONSTRAINT IF EXISTS place_visits_visit_count_check;
ALTER TABLE public.place_visits
  ADD CONSTRAINT place_visits_visit_count_check
  CHECK (visit_count BETWEEN 1 AND 999);
COMMENT ON COLUMN public.place_visits.visit_count IS
  'Total number of visits by this user to this place; older rows default to one.';

-- migrate-v27.sql

-- МЗС v27: активные сессии и серверные размеры Supabase для админ-панели.
-- Выполнить один раз в Supabase SQL Editor после migrate-v26.sql.
-- Клиент пишет heartbeat только для собственной сессии.
-- Глобальную статистику читает сервер с service_role.



CREATE TABLE IF NOT EXISTS public.app_usage_sessions (
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  session_key uuid NOT NULL,
  started_at timestamptz NOT NULL DEFAULT now(),
  last_seen_at timestamptz NOT NULL DEFAULT now(),
  active_seconds bigint NOT NULL DEFAULT 0 CHECK (active_seconds >= 0),
  PRIMARY KEY (user_id, session_key)
);

CREATE INDEX IF NOT EXISTS app_usage_sessions_last_seen_idx
  ON public.app_usage_sessions (last_seen_at DESC);
CREATE INDEX IF NOT EXISTS app_usage_sessions_user_idx
  ON public.app_usage_sessions (user_id);

ALTER TABLE public.app_usage_sessions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.app_usage_sessions FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.app_usage_sessions TO service_role;

CREATE OR REPLACE FUNCTION public.mzs_record_usage_heartbeat(p_session_key uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_user_id uuid := auth.uid();
  v_now timestamptz := clock_timestamp();
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;
  IF p_session_key IS NULL THEN
    RAISE EXCEPTION 'Session key is required';
  END IF;

  INSERT INTO public.app_usage_sessions (
    user_id, session_key, started_at, last_seen_at, active_seconds
  )
  VALUES (v_user_id, p_session_key, v_now, v_now, 0)
  ON CONFLICT (user_id, session_key)
  DO UPDATE SET
    active_seconds = public.app_usage_sessions.active_seconds +
      LEAST(GREATEST(EXTRACT(EPOCH FROM (v_now - public.app_usage_sessions.last_seen_at))::bigint, 0), 90),
    last_seen_at = v_now;
END;
$function$;

REVOKE ALL ON FUNCTION public.mzs_record_usage_heartbeat(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.mzs_record_usage_heartbeat(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.mzs_admin_system_metrics()
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, storage, pg_temp
AS $function$
  SELECT jsonb_build_object(
    'database_size_bytes', pg_database_size(current_database()),
    'storage_file_count', (SELECT count(*) FROM storage.objects),
    'storage_size_bytes', (
      SELECT COALESCE(SUM(
        CASE
          WHEN COALESCE(metadata->>'size', '') ~ '^[0-9]+$'
            THEN (metadata->>'size')::bigint
          ELSE 0
        END
      ), 0)
      FROM storage.objects
    ),
    'storage_by_bucket', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'bucket_id', bucket_id,
        'file_count', file_count,
        'size_bytes', size_bytes
      ) ORDER BY bucket_id)
      FROM (
        SELECT bucket_id, count(*) AS file_count,
          COALESCE(SUM(
            CASE
              WHEN COALESCE(metadata->>'size', '') ~ '^[0-9]+$'
                THEN (metadata->>'size')::bigint
              ELSE 0
            END
          ), 0) AS size_bytes
        FROM storage.objects
        GROUP BY bucket_id
      ) AS buckets
    ), '[]'::jsonb)
  );
$function$;

REVOKE ALL ON FUNCTION public.mzs_admin_system_metrics() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.mzs_admin_system_metrics() TO service_role;

-- migrate-v28.sql

-- МЗС v28: избранные маки на пользователя.
-- Любой участник группы видит сердечки остальных участников, но управлять
-- может только собственным списком избранного.
-- Выполнить один раз в Supabase SQL Editor после migrate-v27.sql.



CREATE TABLE IF NOT EXISTS public.place_favorites (
  restaurant_id uuid NOT NULL REFERENCES public.restaurant_catalog(id) ON DELETE CASCADE,
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (restaurant_id, user_id)
);

CREATE INDEX IF NOT EXISTS place_favorites_user_idx
  ON public.place_favorites(user_id, created_at DESC);
CREATE INDEX IF NOT EXISTS place_favorites_restaurant_idx
  ON public.place_favorites(restaurant_id);

ALTER TABLE public.place_favorites ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.place_favorites FROM PUBLIC, anon;
GRANT SELECT, INSERT, DELETE ON public.place_favorites TO authenticated;

DROP POLICY IF EXISTS "group members can view place favorites" ON public.place_favorites;
CREATE POLICY "group members can view place favorites"
  ON public.place_favorites FOR SELECT TO authenticated
  USING (
    EXISTS (
      SELECT 1
      FROM public.collection_places AS cp
      WHERE cp.restaurant_id = place_favorites.restaurant_id
        AND public.is_collection_member(cp.collection_id)
    )
  );

DROP POLICY IF EXISTS "users can add own place favorites" ON public.place_favorites;
CREATE POLICY "users can add own place favorites"
  ON public.place_favorites FOR INSERT TO authenticated
  WITH CHECK (
    user_id = auth.uid()
    AND EXISTS (
      SELECT 1
      FROM public.collection_places AS cp
      WHERE cp.restaurant_id = place_favorites.restaurant_id
        AND public.is_collection_member(cp.collection_id)
    )
  );

DROP POLICY IF EXISTS "users can remove own place favorites" ON public.place_favorites;
CREATE POLICY "users can remove own place favorites"
  ON public.place_favorites FOR DELETE TO authenticated
  USING (user_id = auth.uid());

DO $$
BEGIN
  ALTER PUBLICATION supabase_realtime ADD TABLE public.place_favorites;
EXCEPTION
  WHEN duplicate_object THEN NULL;
  WHEN undefined_object THEN NULL;
END $$;

-- migrate-v29.sql

-- МЗС v29: разрешить добавление/удаление избранного в истории активности.
-- Выполнить один раз после migrate-v28.sql в Supabase SQL Editor.
-- Также восстанавливает в истории текущие избранные места из их даты created_at.



ALTER TABLE public.collection_activity
  DROP CONSTRAINT IF EXISTS collection_activity_event_type_check;

ALTER TABLE public.collection_activity
  ADD CONSTRAINT collection_activity_event_type_check
  CHECK (event_type IN (
    'place_added',
    'place_removed',
    'impression_saved',
    'place_updated',
    'favorite_added',
    'favorite_removed'
  ));

-- Старые попытки записи не проходили CHECK constraint. Для текущих избранных
-- мест можно восстановить событие добавления по точной дате place_favorites.created_at.
INSERT INTO public.collection_activity (
  collection_id,
  actor_id,
  event_type,
  restaurant_id,
  place_name,
  location_snapshot,
  details,
  created_at
)
SELECT
  cp.collection_id,
  pf.user_id,
  'favorite_added',
  pf.restaurant_id,
  COALESCE(NULLIF(BTRIM(cp.custom_name), ''), 'Мак'),
  '',
  jsonb_build_object('favorite', true, 'backfilled', true),
  pf.created_at
FROM public.place_favorites AS pf
JOIN public.collection_places AS cp
  ON cp.restaurant_id = pf.restaurant_id
JOIN public.members AS m
  ON m.collection_id = cp.collection_id
 AND m.user_id = pf.user_id
WHERE NOT EXISTS (
  SELECT 1
  FROM public.collection_activity AS ca
  WHERE ca.collection_id = cp.collection_id
    AND ca.actor_id = pf.user_id
    AND ca.restaurant_id = pf.restaurant_id
    AND ca.event_type = 'favorite_added'
);

-- migrate-v30.sql

-- МЗС v30: календарные записи отдельных дней посещения.
-- Выполнить один раз после migrate-v29.sql в Supabase SQL Editor.
-- Несколько увеличений счётчика за один день объединяются в одну дневную запись.
-- Для старых данных восстанавливается только известная дата первого посещения;
-- даты прежних повторов не выдумываются.



CREATE TABLE IF NOT EXISTS public.place_visit_days (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  restaurant_id uuid NOT NULL REFERENCES public.restaurant_catalog(id) ON DELETE CASCADE,
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  visited_on date NOT NULL,
  visit_count integer NOT NULL DEFAULT 1 CHECK (visit_count BETWEEN 1 AND 999),
  legacy_seed boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT place_visit_days_unique UNIQUE (restaurant_id, user_id, visited_on)
);

CREATE INDEX IF NOT EXISTS place_visit_days_user_date_idx
  ON public.place_visit_days (user_id, visited_on DESC);
CREATE INDEX IF NOT EXISTS place_visit_days_restaurant_date_idx
  ON public.place_visit_days (restaurant_id, visited_on DESC);

ALTER TABLE public.place_visit_days
  ADD COLUMN IF NOT EXISTS legacy_seed boolean NOT NULL DEFAULT false;

ALTER TABLE public.collection_activity
  ADD COLUMN IF NOT EXISTS operation_id uuid;
CREATE UNIQUE INDEX IF NOT EXISTS collection_activity_operation_unique
  ON public.collection_activity (operation_id, collection_id, event_type);

ALTER TABLE public.place_visit_days ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.place_visit_days FROM PUBLIC, anon;
GRANT SELECT, DELETE ON public.place_visit_days TO authenticated;

DROP POLICY IF EXISTS "group members can view visit days" ON public.place_visit_days;
CREATE POLICY "group members can view visit days"
  ON public.place_visit_days FOR SELECT TO authenticated
  USING (public.is_restaurant_in_my_groups(restaurant_id));

DROP POLICY IF EXISTS "users can delete own visit days" ON public.place_visit_days;
CREATE POLICY "users can delete own visit days"
  ON public.place_visit_days FOR DELETE TO authenticated
  USING (user_id = auth.uid());

-- Operation IDs make offline retries idempotent: a request that reached Postgres
-- but lost its response can be safely replayed without counting the same visits twice.
CREATE TABLE IF NOT EXISTS public.place_visit_day_operations (
  operation_id uuid PRIMARY KEY,
  restaurant_id uuid NOT NULL REFERENCES public.restaurant_catalog(id) ON DELETE CASCADE,
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  visited_on date NOT NULL,
  visit_count_delta integer NOT NULL CHECK (visit_count_delta BETWEEN 1 AND 999),
  created_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.place_visit_day_operations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.place_visit_day_operations FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.mzs_record_place_visit_day(
  p_operation_id uuid,
  p_restaurant_id uuid,
  p_visited_on date,
  p_visit_count_delta integer DEFAULT 1
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_user_id uuid := auth.uid();
  v_inserted integer;
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;
  IF p_operation_id IS NULL OR p_restaurant_id IS NULL OR p_visited_on IS NULL THEN
    RAISE EXCEPTION 'Visit operation, place and date are required';
  END IF;
  IF p_visit_count_delta IS NULL OR p_visit_count_delta < 1 OR p_visit_count_delta > 999 THEN
    RAISE EXCEPTION 'Visit increment must be between 1 and 999';
  END IF;
  IF NOT public.is_restaurant_in_my_groups(p_restaurant_id) THEN
    RAISE EXCEPTION 'Place is not available in your groups';
  END IF;

  INSERT INTO public.place_visit_day_operations (
    operation_id, restaurant_id, user_id, visited_on, visit_count_delta
  )
  VALUES (p_operation_id, p_restaurant_id, v_user_id, p_visited_on, p_visit_count_delta)
  ON CONFLICT (operation_id) DO NOTHING;

  GET DIAGNOSTICS v_inserted = ROW_COUNT;
  IF v_inserted = 0 THEN
    RETURN;
  END IF;

  INSERT INTO public.place_visit_days (
    restaurant_id, user_id, visited_on, visit_count
  )
  VALUES (p_restaurant_id, v_user_id, p_visited_on, p_visit_count_delta)
  ON CONFLICT (restaurant_id, user_id, visited_on)
  DO UPDATE SET
    visit_count = LEAST(999, public.place_visit_days.visit_count + EXCLUDED.visit_count),
    legacy_seed = false,
    updated_at = clock_timestamp();
END;
$function$;

REVOKE ALL ON FUNCTION public.mzs_record_place_visit_day(uuid, uuid, date, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.mzs_record_place_visit_day(uuid, uuid, date, integer) TO authenticated;

CREATE OR REPLACE FUNCTION public.mzs_move_place_visit_day(
  p_operation_id uuid,
  p_restaurant_id uuid,
  p_from_date date,
  p_to_date date
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_user_id uuid := auth.uid();
  v_inserted integer;
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;
  IF p_operation_id IS NULL OR p_restaurant_id IS NULL OR p_from_date IS NULL OR p_to_date IS NULL THEN
    RAISE EXCEPTION 'Visit date change is incomplete';
  END IF;
  IF p_from_date = p_to_date THEN
    RETURN;
  END IF;
  IF NOT public.is_restaurant_in_my_groups(p_restaurant_id) THEN
    RAISE EXCEPTION 'Place is not available in your groups';
  END IF;

  INSERT INTO public.place_visit_day_operations (
    operation_id, restaurant_id, user_id, visited_on, visit_count_delta
  )
  VALUES (p_operation_id, p_restaurant_id, v_user_id, p_to_date, 1)
  ON CONFLICT (operation_id) DO NOTHING;

  GET DIAGNOSTICS v_inserted = ROW_COUNT;
  IF v_inserted = 0 THEN
    RETURN;
  END IF;

  DELETE FROM public.place_visit_days
  WHERE restaurant_id = p_restaurant_id
    AND user_id = v_user_id
    AND visited_on = p_from_date
    AND visit_count <= 1;

  UPDATE public.place_visit_days
  SET visit_count = visit_count - 1, updated_at = clock_timestamp()
  WHERE restaurant_id = p_restaurant_id
    AND user_id = v_user_id
    AND visited_on = p_from_date;

  INSERT INTO public.place_visit_days (restaurant_id, user_id, visited_on, visit_count)
  VALUES (p_restaurant_id, v_user_id, p_to_date, 1)
  ON CONFLICT (restaurant_id, user_id, visited_on)
  DO UPDATE SET
    visit_count = LEAST(999, public.place_visit_days.visit_count + 1),
    legacy_seed = false,
    updated_at = clock_timestamp();
END;
$function$;

REVOKE ALL ON FUNCTION public.mzs_move_place_visit_day(uuid, uuid, date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.mzs_move_place_visit_day(uuid, uuid, date, date) TO authenticated;


CREATE OR REPLACE FUNCTION public.mzs_remove_place_visit_days(
  p_operation_id uuid,
  p_restaurant_id uuid,
  p_count_delta integer DEFAULT 1
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_user_id uuid := auth.uid();
  v_inserted integer;
  v_remaining integer;
  v_day record;
  v_take integer;
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;
  IF p_operation_id IS NULL OR p_restaurant_id IS NULL THEN
    RAISE EXCEPTION 'Visit operation and place are required';
  END IF;
  IF p_count_delta IS NULL OR p_count_delta < 1 OR p_count_delta > 999 THEN
    RAISE EXCEPTION 'Visit decrement must be between 1 and 999';
  END IF;
  IF NOT public.is_restaurant_in_my_groups(p_restaurant_id) THEN
    RAISE EXCEPTION 'Place is not available in your groups';
  END IF;

  INSERT INTO public.place_visit_day_operations (
    operation_id, restaurant_id, user_id, visited_on, visit_count_delta
  )
  VALUES (p_operation_id, p_restaurant_id, v_user_id, current_date, p_count_delta)
  ON CONFLICT (operation_id) DO NOTHING;

  GET DIAGNOSTICS v_inserted = ROW_COUNT;
  IF v_inserted = 0 THEN
    RETURN;
  END IF;

  v_remaining := p_count_delta;
  FOR v_day IN
    SELECT id, visit_count
    FROM public.place_visit_days
    WHERE restaurant_id = p_restaurant_id
      AND user_id = v_user_id
      AND legacy_seed = false
    ORDER BY visited_on DESC
    FOR UPDATE
  LOOP
    EXIT WHEN v_remaining <= 0;
    v_take := LEAST(v_remaining, v_day.visit_count);
    IF v_take >= v_day.visit_count THEN
      DELETE FROM public.place_visit_days WHERE id = v_day.id;
    ELSE
      UPDATE public.place_visit_days
      SET visit_count = visit_count - v_take, updated_at = clock_timestamp()
      WHERE id = v_day.id;
    END IF;
    v_remaining := v_remaining - v_take;
  END LOOP;
END;
$function$;

REVOKE ALL ON FUNCTION public.mzs_remove_place_visit_days(uuid, uuid, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.mzs_remove_place_visit_days(uuid, uuid, integer) TO authenticated;

-- Backfill only the first visit date that the old schema actually knows.
INSERT INTO public.place_visit_days (restaurant_id, user_id, visited_on, visit_count, legacy_seed)
SELECT restaurant_id, user_id, visited_on, 1, true
FROM public.place_visits
ON CONFLICT (restaurant_id, user_id, visited_on) DO NOTHING;

-- migrate-v31.sql

-- МЗС v31: глобальные настройки внешнего оформления.
-- Выполнить один раз в Supabase SQL Editor на существующей базе.
-- Новогодняя тема по умолчанию выключена. Переключать её может только администратор через Worker.



-- МЗС v31: глобальные настройки внешнего оформления.
-- Новогодняя тема управляется администратором и синхронизируется у всех пользователей.

CREATE TABLE IF NOT EXISTS public.global_app_settings (
  setting_key text PRIMARY KEY CHECK (setting_key = 'global'),
  holiday_theme_enabled boolean NOT NULL DEFAULT false,
  updated_at timestamptz NOT NULL DEFAULT now(),
  updated_by uuid REFERENCES auth.users(id) ON DELETE SET NULL
);

INSERT INTO public.global_app_settings (setting_key, holiday_theme_enabled)
VALUES ('global', false)
ON CONFLICT (setting_key) DO NOTHING;

ALTER TABLE public.global_app_settings ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.global_app_settings FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.global_app_settings TO authenticated;
GRANT ALL ON public.global_app_settings TO service_role;

DROP POLICY IF EXISTS "authenticated users can read global app settings" ON public.global_app_settings;
CREATE POLICY "authenticated users can read global app settings"
  ON public.global_app_settings
  FOR SELECT TO authenticated
  USING (true);

DO $$
BEGIN
  ALTER PUBLICATION supabase_realtime ADD TABLE public.global_app_settings;
EXCEPTION
  WHEN duplicate_object THEN NULL;
  WHEN undefined_object THEN NULL;
END $$;

-- migrate-v32.sql

-- МЗС v32: глобальный выбор одной из десяти форм новогодней гирлянды.
-- Выполнить один раз в Supabase SQL Editor. Выбор хранится в общей строке настроек
-- и автоматически синхронизируется со всеми открытыми приложениями через Realtime.



ALTER TABLE public.global_app_settings
  ADD COLUMN IF NOT EXISTS garland_variant smallint NOT NULL DEFAULT 1;

UPDATE public.global_app_settings
SET garland_variant = 1
WHERE garland_variant IS NULL OR garland_variant < 1 OR garland_variant > 10;

ALTER TABLE public.global_app_settings
  ALTER COLUMN garland_variant SET DEFAULT 1,
  ALTER COLUMN garland_variant SET NOT NULL;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM pg_constraint
    WHERE conrelid = 'public.global_app_settings'::regclass
      AND conname = 'global_app_settings_garland_variant_range'
  ) THEN
    ALTER TABLE public.global_app_settings
      ADD CONSTRAINT global_app_settings_garland_variant_range
      CHECK (garland_variant BETWEEN 1 AND 10);
  END IF;
END $$;

-- migrate-v33.sql

-- Some installations made with the old setup.sql lack these objects.

-- Compatibility with v17.
ALTER TABLE public.user_profiles
  ADD COLUMN IF NOT EXISTS display_name text;

-- Backfill each account's canonical name from its most recently joined group.
UPDATE public.user_profiles AS profile
SET display_name = COALESCE(
  NULLIF(BTRIM(profile.display_name), ''),
  NULLIF(BTRIM(auth_user.raw_user_meta_data->>'display_name'), ''),
  NULLIF((
    SELECT member.display_name
    FROM public.members AS member
    WHERE member.user_id = profile.user_id
    ORDER BY member.joined_at DESC NULLS LAST
    LIMIT 1
  ), ''),
  NULLIF(split_part(auth_user.email, '@', 1), '')
)
FROM auth.users AS auth_user
WHERE auth_user.id = profile.user_id
  AND NULLIF(BTRIM(profile.display_name), '') IS NULL;

-- New registrations store the account name from auth user metadata exactly once.
CREATE OR REPLACE FUNCTION public.mzs_create_user_profile()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
BEGIN
  INSERT INTO public.user_profiles (user_id, color_hex, display_name)
  VALUES (
    NEW.id,
    public.mzs_default_member_color(NEW.id),
    NULLIF(BTRIM(NEW.raw_user_meta_data->>'display_name'), '')
  )
  ON CONFLICT (user_id) DO UPDATE
  SET display_name = COALESCE(
    NULLIF(public.user_profiles.display_name, ''),
    EXCLUDED.display_name
  );
  RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS on_auth_user_created_mzs_profile ON auth.users;
CREATE TRIGGER on_auth_user_created_mzs_profile
  AFTER INSERT ON auth.users
  FOR EACH ROW
  EXECUTE FUNCTION public.mzs_create_user_profile();

-- Update both the canonical profile and legacy group copies for old screens/RPCs.
CREATE OR REPLACE FUNCTION public.update_my_display_name(p_display_name text)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_name text := btrim(regexp_replace(coalesce(p_display_name, ''), '\s+', ' ', 'g'));
  v_updated integer;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;
  IF v_name = '' THEN
    RAISE EXCEPTION 'Display name cannot be empty';
  END IF;
  IF char_length(v_name) > 24 THEN
    RAISE EXCEPTION 'Display name must be 24 characters or fewer';
  END IF;

  INSERT INTO public.user_profiles (user_id, display_name)
  VALUES (auth.uid(), v_name)
  ON CONFLICT (user_id) DO UPDATE SET display_name = EXCLUDED.display_name;

  UPDATE public.members
  SET display_name = v_name
  WHERE user_id = auth.uid();

  GET DIAGNOSTICS v_updated = ROW_COUNT;
  RETURN v_updated;
END;
$function$;

REVOKE ALL ON FUNCTION public.update_my_display_name(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.update_my_display_name(text) TO authenticated;



-- Compatibility with v27.
CREATE TABLE IF NOT EXISTS public.app_usage_sessions (
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  session_key uuid NOT NULL,
  started_at timestamptz NOT NULL DEFAULT now(),
  last_seen_at timestamptz NOT NULL DEFAULT now(),
  active_seconds bigint NOT NULL DEFAULT 0 CHECK (active_seconds >= 0),
  PRIMARY KEY (user_id, session_key)
);

CREATE INDEX IF NOT EXISTS app_usage_sessions_last_seen_idx
  ON public.app_usage_sessions (last_seen_at DESC);
CREATE INDEX IF NOT EXISTS app_usage_sessions_user_idx
  ON public.app_usage_sessions (user_id);

ALTER TABLE public.app_usage_sessions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.app_usage_sessions FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.app_usage_sessions TO service_role;

CREATE OR REPLACE FUNCTION public.mzs_record_usage_heartbeat(p_session_key uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_user_id uuid := auth.uid();
  v_now timestamptz := clock_timestamp();
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;
  IF p_session_key IS NULL THEN
    RAISE EXCEPTION 'Session key is required';
  END IF;

  INSERT INTO public.app_usage_sessions (
    user_id, session_key, started_at, last_seen_at, active_seconds
  )
  VALUES (v_user_id, p_session_key, v_now, v_now, 0)
  ON CONFLICT (user_id, session_key)
  DO UPDATE SET
    active_seconds = public.app_usage_sessions.active_seconds +
      LEAST(GREATEST(EXTRACT(EPOCH FROM (v_now - public.app_usage_sessions.last_seen_at))::bigint, 0), 90),
    last_seen_at = v_now;
END;
$function$;

REVOKE ALL ON FUNCTION public.mzs_record_usage_heartbeat(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.mzs_record_usage_heartbeat(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.mzs_admin_system_metrics()
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, storage, pg_temp
AS $function$
  SELECT jsonb_build_object(
    'database_size_bytes', pg_database_size(current_database()),
    'storage_file_count', (SELECT count(*) FROM storage.objects),
    'storage_size_bytes', (
      SELECT COALESCE(SUM(
        CASE
          WHEN COALESCE(metadata->>'size', '') ~ '^[0-9]+$'
            THEN (metadata->>'size')::bigint
          ELSE 0
        END
      ), 0)
      FROM storage.objects
    ),
    'storage_by_bucket', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'bucket_id', bucket_id,
        'file_count', file_count,
        'size_bytes', size_bytes
      ) ORDER BY bucket_id)
      FROM (
        SELECT bucket_id, count(*) AS file_count,
          COALESCE(SUM(
            CASE
              WHEN COALESCE(metadata->>'size', '') ~ '^[0-9]+$'
                THEN (metadata->>'size')::bigint
              ELSE 0
            END
          ), 0) AS size_bytes
        FROM storage.objects
        GROUP BY bucket_id
      ) AS buckets
    ), '[]'::jsonb)
  );
$function$;

REVOKE ALL ON FUNCTION public.mzs_admin_system_metrics() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.mzs_admin_system_metrics() TO service_role;



-- Compatibility with v28.
CREATE TABLE IF NOT EXISTS public.place_favorites (
  restaurant_id uuid NOT NULL REFERENCES public.restaurant_catalog(id) ON DELETE CASCADE,
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (restaurant_id, user_id)
);

CREATE INDEX IF NOT EXISTS place_favorites_user_idx
  ON public.place_favorites(user_id, created_at DESC);
CREATE INDEX IF NOT EXISTS place_favorites_restaurant_idx
  ON public.place_favorites(restaurant_id);

ALTER TABLE public.place_favorites ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.place_favorites FROM PUBLIC, anon;
GRANT SELECT, INSERT, DELETE ON public.place_favorites TO authenticated;

DROP POLICY IF EXISTS "group members can view place favorites" ON public.place_favorites;
CREATE POLICY "group members can view place favorites"
  ON public.place_favorites FOR SELECT TO authenticated
  USING (
    EXISTS (
      SELECT 1
      FROM public.collection_places AS cp
      WHERE cp.restaurant_id = place_favorites.restaurant_id
        AND public.is_collection_member(cp.collection_id)
    )
  );

DROP POLICY IF EXISTS "users can add own place favorites" ON public.place_favorites;
CREATE POLICY "users can add own place favorites"
  ON public.place_favorites FOR INSERT TO authenticated
  WITH CHECK (
    user_id = auth.uid()
    AND EXISTS (
      SELECT 1
      FROM public.collection_places AS cp
      WHERE cp.restaurant_id = place_favorites.restaurant_id
        AND public.is_collection_member(cp.collection_id)
    )
  );

DROP POLICY IF EXISTS "users can remove own place favorites" ON public.place_favorites;
CREATE POLICY "users can remove own place favorites"
  ON public.place_favorites FOR DELETE TO authenticated
  USING (user_id = auth.uid());

DO $$
BEGIN
  ALTER PUBLICATION supabase_realtime ADD TABLE public.place_favorites;
EXCEPTION
  WHEN duplicate_object THEN NULL;
  WHEN undefined_object THEN NULL;
END $$;




CREATE TABLE IF NOT EXISTS public.personal_place_saves (
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  restaurant_id uuid NOT NULL REFERENCES public.restaurant_catalog(id) ON DELETE CASCADE,
  PRIMARY KEY (user_id, restaurant_id)
);
ALTER TABLE public.personal_place_saves ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.personal_place_saves FROM PUBLIC, anon, authenticated;

INSERT INTO public.personal_place_saves (user_id, restaurant_id)
SELECT DISTINCT user_id, restaurant_id FROM public.collection_place_saves
ON CONFLICT DO NOTHING;

CREATE OR REPLACE FUNCTION public.mzs_sync_place_save_to_group()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
  INSERT INTO public.personal_place_saves (user_id, restaurant_id)
  VALUES (NEW.user_id, NEW.restaurant_id) ON CONFLICT DO NOTHING;
  INSERT INTO public.collection_places (collection_id, restaurant_id, added_by)
  VALUES (NEW.collection_id, NEW.restaurant_id, NEW.user_id) ON CONFLICT DO NOTHING;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.mzs_copy_saved_places_to_new_member()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
  INSERT INTO public.collection_place_saves (collection_id, restaurant_id, user_id)
  SELECT NEW.collection_id, saved.restaurant_id, NEW.user_id
  FROM public.personal_place_saves AS saved WHERE saved.user_id = NEW.user_id
  ON CONFLICT DO NOTHING;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.mzs_unsave_place(p_restaurant_id uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'Authentication required'; END IF;
  DELETE FROM public.collection_place_saves
    WHERE user_id = auth.uid() AND restaurant_id = p_restaurant_id;
  DELETE FROM public.personal_place_saves
    WHERE user_id = auth.uid() AND restaurant_id = p_restaurant_id;
END;
$$;
REVOKE ALL ON FUNCTION public.mzs_unsave_place(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.mzs_unsave_place(uuid) TO authenticated;

CREATE TABLE IF NOT EXISTS public.visit_save_operations (
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  operation_id uuid NOT NULL,
  restaurant_id uuid NOT NULL REFERENCES public.restaurant_catalog(id) ON DELETE CASCADE,
  changed boolean NOT NULL,
  PRIMARY KEY (user_id, operation_id)
);
ALTER TABLE public.visit_save_operations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.visit_save_operations FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.mzs_save_visit(
  p_restaurant_id uuid, p_operation_id uuid, p_visited_on date, p_visit_count integer,
  p_note text, p_visit_day date, p_add_only boolean, p_expected jsonb,
  p_scores jsonb, p_clear_rating boolean
) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
  v_user uuid := auth.uid();
  v_previous public.place_visits%ROWTYPE;
  v_changed boolean;
  v_delta integer;
BEGIN
  IF v_user IS NULL OR NOT public.is_restaurant_in_my_groups(p_restaurant_id) THEN
    RAISE EXCEPTION 'Место недоступно в твоих группах';
  END IF;
  IF p_operation_id IS NULL OR p_visited_on IS NULL OR p_visit_day IS NULL
     OR p_visit_count IS NULL OR p_visit_count NOT BETWEEN 1 AND 999 THEN
    RAISE EXCEPTION 'Проверь дату и количество посещений';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended(v_user::text || ':' || p_restaurant_id::text, 0));
  SELECT changed INTO v_changed FROM public.visit_save_operations
    WHERE user_id = v_user AND operation_id = p_operation_id AND restaurant_id = p_restaurant_id;
  IF FOUND THEN RETURN v_changed; END IF;

  SELECT * INTO v_previous FROM public.place_visits
    WHERE user_id = v_user AND restaurant_id = p_restaurant_id FOR UPDATE;
  IF p_add_only AND v_previous.id IS NOT NULL THEN
    INSERT INTO public.visit_save_operations VALUES (v_user, p_operation_id, p_restaurant_id, false);
    RETURN false;
  END IF;
  IF NOT p_add_only AND p_expected IS DISTINCT FROM (
    CASE WHEN v_previous.id IS NULL THEN NULL::jsonb ELSE
      jsonb_build_object('date', v_previous.visited_on, 'count', v_previous.visit_count, 'note', v_previous.note)
    END) THEN
    RAISE EXCEPTION 'Посещение уже изменилось. Обнови карточку и проверь данные перед сохранением.';
  END IF;

  v_delta := p_visit_count - COALESCE(v_previous.visit_count, 0);
  IF v_previous.id IS NOT NULL AND v_previous.visited_on <> p_visited_on THEN
    IF NOT EXISTS (SELECT 1 FROM public.place_visit_days WHERE user_id = v_user
      AND restaurant_id = p_restaurant_id AND visited_on = v_previous.visited_on) THEN
      RAISE EXCEPTION 'Не удалось найти исходную дату. Обнови карточку.';
    END IF;
    PERFORM public.mzs_move_place_visit_day(gen_random_uuid(), p_restaurant_id, v_previous.visited_on, p_visited_on);
  END IF;
  IF v_delta > 0 THEN
    PERFORM public.mzs_record_place_visit_day(gen_random_uuid(), p_restaurant_id, p_visit_day, v_delta);
  ELSIF v_delta < 0 THEN
    PERFORM public.mzs_remove_place_visit_days(gen_random_uuid(), p_restaurant_id, -v_delta);
  END IF;
  INSERT INTO public.place_visits (restaurant_id, user_id, visited_on, visit_count, note)
  VALUES (p_restaurant_id, v_user, p_visited_on, p_visit_count, COALESCE(p_note, ''))
  ON CONFLICT (restaurant_id, user_id) DO UPDATE SET
    visited_on = EXCLUDED.visited_on, visit_count = EXCLUDED.visit_count, note = EXCLUDED.note;
  IF p_scores IS NOT NULL THEN
    INSERT INTO public.place_ratings (restaurant_id, user_id, room, location, food, vibe)
    VALUES (p_restaurant_id, v_user, (p_scores->>'room')::integer, (p_scores->>'location')::integer,
      (p_scores->>'food')::integer, (p_scores->>'vibe')::integer)
    ON CONFLICT (restaurant_id, user_id) DO UPDATE SET room = EXCLUDED.room, location = EXCLUDED.location,
      food = EXCLUDED.food, vibe = EXCLUDED.vibe, updated_at = clock_timestamp();
  ELSIF p_clear_rating THEN
    DELETE FROM public.place_ratings WHERE user_id = v_user AND restaurant_id = p_restaurant_id;
  END IF;
  INSERT INTO public.visit_save_operations VALUES (v_user, p_operation_id, p_restaurant_id, true);
  RETURN true;
END;
$$;
REVOKE ALL ON FUNCTION public.mzs_save_visit(uuid, uuid, date, integer, text, date, boolean, jsonb, jsonb, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.mzs_save_visit(uuid, uuid, date, integer, text, date, boolean, jsonb, jsonb, boolean) TO authenticated;

CREATE OR REPLACE FUNCTION public.mzs_delete_visit(p_restaurant_id uuid, p_unsave boolean DEFAULT false)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
  v_user uuid := auth.uid();
BEGIN
  IF v_user IS NULL THEN RAISE EXCEPTION 'Authentication required'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended(v_user::text || ':' || p_restaurant_id::text, 0));
  DELETE FROM public.place_visit_days WHERE user_id = v_user AND restaurant_id = p_restaurant_id;
  DELETE FROM public.place_visits WHERE user_id = v_user AND restaurant_id = p_restaurant_id;
  DELETE FROM public.place_ratings WHERE user_id = v_user AND restaurant_id = p_restaurant_id;
  IF p_unsave THEN
    DELETE FROM public.place_favorites WHERE user_id = v_user AND restaurant_id = p_restaurant_id;
    PERFORM public.mzs_unsave_place(p_restaurant_id);
  END IF;
END;
$$;
REVOKE ALL ON FUNCTION public.mzs_delete_visit(uuid, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.mzs_delete_visit(uuid, boolean) TO authenticated;

NOTIFY pgrst, 'reload schema';
COMMIT;
