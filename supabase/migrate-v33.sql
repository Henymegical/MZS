BEGIN;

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

NOTIFY pgrst, 'reload schema';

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

NOTIFY pgrst, 'reload schema';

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

NOTIFY pgrst, 'reload schema';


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
