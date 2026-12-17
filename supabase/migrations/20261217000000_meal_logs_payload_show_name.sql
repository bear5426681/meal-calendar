-- Resolve allowed_users.show_name for log payloads
CREATE OR REPLACE FUNCTION public.member_show_name(p_user_id uuid)
RETURNS text
LANGUAGE sql
STABLE
SET search_path TO 'public'
AS $$
  SELECT COALESCE(
    (SELECT show_name FROM public.allowed_users WHERE user_id = p_user_id LIMIT 1),
    NULL
  );
$$;

CREATE OR REPLACE FUNCTION public.upsert_meal(
  p_meal_date date,
  p_responsible_user uuid DEFAULT NULL,
  p_dish_name text DEFAULT NULL,
  p_notes text DEFAULT NULL,
  p_reason text DEFAULT NULL
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
DECLARE
  v_meal_id uuid;
  v_old public.meals%ROWTYPE;
BEGIN
  PERFORM public.assert_allowed();

  SELECT * INTO v_old FROM public.meals
  WHERE meal_date = p_meal_date AND meal_type = 'lunch';

  IF NOT FOUND THEN
    INSERT INTO public.meals (meal_date, meal_type, responsible_user, dish_name, notes)
    VALUES (p_meal_date, 'lunch', p_responsible_user, p_dish_name, p_notes)
    RETURNING id INTO v_meal_id;

    INSERT INTO public.meal_logs (meal_id, changed_by, change_type, payload, reason)
    VALUES (
      v_meal_id, auth.uid(), 'create',
      jsonb_strip_nulls(jsonb_build_object(
        'responsible_name', public.member_show_name(p_responsible_user),
        'dish_name', p_dish_name,
        'notes', p_notes
      )),
      p_reason
    );
  ELSE
    v_meal_id := v_old.id;
    UPDATE public.meals SET
      responsible_user = p_responsible_user,
      dish_name = p_dish_name,
      notes = p_notes,
      updated_at = now()
    WHERE id = v_meal_id;

    IF v_old.responsible_user IS DISTINCT FROM p_responsible_user THEN
      INSERT INTO public.meal_logs (meal_id, changed_by, from_user, to_user, change_type, payload, reason)
      VALUES (
        v_meal_id, auth.uid(), v_old.responsible_user, p_responsible_user, 'assignee',
        jsonb_build_object(
          'from', public.member_show_name(v_old.responsible_user),
          'to', public.member_show_name(p_responsible_user)
        ),
        p_reason
      );
    END IF;

    IF v_old.dish_name IS DISTINCT FROM p_dish_name THEN
      INSERT INTO public.meal_logs (meal_id, changed_by, change_type, payload, reason)
      VALUES (
        v_meal_id, auth.uid(), 'dish',
        jsonb_build_object('from', v_old.dish_name, 'to', p_dish_name),
        p_reason
      );
    END IF;

    IF v_old.notes IS DISTINCT FROM p_notes THEN
      INSERT INTO public.meal_logs (meal_id, changed_by, change_type, payload, reason)
      VALUES (
        v_meal_id, auth.uid(), 'notes',
        jsonb_build_object('from', v_old.notes, 'to', p_notes),
        p_reason
      );
    END IF;
  END IF;

  RETURN v_meal_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.swap_meal_assignees(
  p_date_a date,
  p_date_b date,
  p_reason text DEFAULT NULL
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
DECLARE
  v_meal_a public.meals%ROWTYPE;
  v_meal_b public.meals%ROWTYPE;
  v_user_a uuid;
  v_user_b uuid;
BEGIN
  PERFORM public.assert_allowed();

  SELECT * INTO v_meal_a FROM public.meals WHERE meal_date = p_date_a AND meal_type = 'lunch';
  IF v_meal_a.id IS NULL THEN
    INSERT INTO public.meals (meal_date, meal_type) VALUES (p_date_a, 'lunch') RETURNING * INTO v_meal_a;
  END IF;

  SELECT * INTO v_meal_b FROM public.meals WHERE meal_date = p_date_b AND meal_type = 'lunch';
  IF v_meal_b.id IS NULL THEN
    INSERT INTO public.meals (meal_date, meal_type) VALUES (p_date_b, 'lunch') RETURNING * INTO v_meal_b;
  END IF;

  v_user_a := v_meal_a.responsible_user;
  v_user_b := v_meal_b.responsible_user;

  UPDATE public.meals SET responsible_user = v_user_b, updated_at = now() WHERE id = v_meal_a.id;
  UPDATE public.meals SET responsible_user = v_user_a, updated_at = now() WHERE id = v_meal_b.id;

  INSERT INTO public.meal_logs (meal_id, changed_by, from_user, to_user, change_type, payload, reason)
  VALUES (
    v_meal_a.id, auth.uid(), v_user_a, v_user_b, 'swap',
    jsonb_build_object(
      'swap_with_date', p_date_b,
      'from', public.member_show_name(v_user_a),
      'to', public.member_show_name(v_user_b)
    ),
    p_reason
  );
  INSERT INTO public.meal_logs (meal_id, changed_by, from_user, to_user, change_type, payload, reason)
  VALUES (
    v_meal_b.id, auth.uid(), v_user_b, v_user_a, 'swap',
    jsonb_build_object(
      'swap_with_date', p_date_a,
      'from', public.member_show_name(v_user_b),
      'to', public.member_show_name(v_user_a)
    ),
    p_reason
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.move_meal_assignee(
  p_from_date date,
  p_to_date date,
  p_reason text DEFAULT NULL
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
DECLARE
  v_from public.meals%ROWTYPE;
  v_to public.meals%ROWTYPE;
  v_user uuid;
  v_to_old uuid;
BEGIN
  PERFORM public.assert_allowed();

  SELECT * INTO v_from FROM public.meals WHERE meal_date = p_from_date AND meal_type = 'lunch';
  IF v_from.id IS NULL OR v_from.responsible_user IS NULL THEN
    RAISE EXCEPTION 'no_assignee_on_source';
  END IF;
  v_user := v_from.responsible_user;

  SELECT * INTO v_to FROM public.meals WHERE meal_date = p_to_date AND meal_type = 'lunch';
  IF v_to.id IS NULL THEN
    INSERT INTO public.meals (meal_date, meal_type, responsible_user)
    VALUES (p_to_date, 'lunch', v_user) RETURNING * INTO v_to;
    v_to_old := NULL;
  ELSE
    v_to_old := v_to.responsible_user;
    UPDATE public.meals SET responsible_user = v_user, updated_at = now() WHERE id = v_to.id;
  END IF;

  UPDATE public.meals SET responsible_user = NULL, updated_at = now() WHERE id = v_from.id;

  INSERT INTO public.meal_logs (meal_id, changed_by, from_user, to_user, change_type, payload, reason)
  VALUES (
    v_from.id, auth.uid(), v_user, NULL, 'move',
    jsonb_build_object(
      'to_date', p_to_date,
      'from', public.member_show_name(v_user),
      'to', NULL
    ),
    p_reason
  );
  INSERT INTO public.meal_logs (meal_id, changed_by, from_user, to_user, change_type, payload, reason)
  VALUES (
    v_to.id, auth.uid(), v_to_old, v_user, 'move',
    jsonb_build_object(
      'from_date', p_from_date,
      'from', public.member_show_name(v_to_old),
      'to', public.member_show_name(v_user)
    ),
    p_reason
  );
END;
$$;

-- Backfill existing payloads: UUID -> show_name
UPDATE public.meal_logs ml
SET payload = jsonb_set(
  payload - 'responsible_user',
  '{responsible_name}',
  to_jsonb(public.member_show_name((ml.payload->>'responsible_user')::uuid)),
  true
)
WHERE ml.payload ? 'responsible_user'
  AND (ml.payload->>'responsible_user') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';

UPDATE public.meal_logs ml
SET payload = jsonb_set(
  payload,
  '{from}',
  to_jsonb(public.member_show_name((ml.payload->>'from')::uuid)),
  true
)
WHERE ml.payload ? 'from'
  AND (ml.payload->>'from') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';

UPDATE public.meal_logs ml
SET payload = jsonb_set(
  payload,
  '{to}',
  to_jsonb(public.member_show_name((ml.payload->>'to')::uuid)),
  true
)
WHERE ml.payload ? 'to'
  AND (ml.payload->>'to') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
