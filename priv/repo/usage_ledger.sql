CREATE TABLE public.usage_accounts (
  tenant_id uuid PRIMARY KEY REFERENCES public.tenants(id),
  plan text NOT NULL CHECK (plan IN ('free', 'trial', 'credits', 'pro')),
  period_start timestamptz NOT NULL,
  period_end timestamptz NOT NULL CHECK (period_end > period_start),
  sandbox_limit_seconds bigint NOT NULL CHECK (sandbox_limit_seconds >= 0),
  storage_limit_bytes bigint NOT NULL CHECK (storage_limit_bytes >= 0),
  project_limit integer NOT NULL CHECK (project_limit >= 0),
  concurrency_limit integer NOT NULL CHECK (concurrency_limit >= 0)
);
-- next
CREATE TABLE public.usage_grants (
  id bigserial PRIMARY KEY,
  tenant_id uuid NOT NULL REFERENCES public.usage_accounts(tenant_id),
  kind text NOT NULL CHECK (kind IN ('allowance', 'top_up', 'fit', 'pack_fit', 'trial')),
  reference text NOT NULL CHECK (length(reference) BETWEEN 1 AND 200),
  credits numeric(20,9) NOT NULL CHECK (credits > 0 AND credits <> 'NaN'::numeric),
  remaining numeric(20,9) NOT NULL CHECK (remaining >= 0 AND remaining <= credits),
  starts_at timestamptz NOT NULL,
  expires_at timestamptz NOT NULL CHECK (expires_at > starts_at),
  UNIQUE (tenant_id, reference)
);
-- next
CREATE TABLE public.usage_resources (
  tenant_id uuid NOT NULL REFERENCES public.usage_accounts(tenant_id),
  kind text NOT NULL CHECK (kind IN ('project', 'current_bytes', 'retained_bytes')),
  key text NOT NULL CHECK (length(key) BETWEEN 1 AND 200),
  amount bigint NOT NULL CHECK (amount >= 0),
  PRIMARY KEY (tenant_id, kind, key)
);
-- next
CREATE TABLE public.usage_sessions (
  id uuid PRIMARY KEY,
  tenant_id uuid NOT NULL REFERENCES public.usage_accounts(tenant_id),
  active boolean NOT NULL DEFAULT true,
  inserted_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
-- next
CREATE TABLE public.usage_reservations (
  id uuid PRIMARY KEY,
  tenant_id uuid NOT NULL REFERENCES public.usage_accounts(tenant_id),
  session_id uuid NOT NULL REFERENCES public.usage_sessions(id),
  credits numeric(20,9) NOT NULL CHECK (credits > 0 AND credits <> 'NaN'::numeric),
  sandbox_seconds bigint NOT NULL CHECK (sandbox_seconds >= 0),
  fit boolean NOT NULL,
  state text NOT NULL DEFAULT 'reserved' CHECK (state IN ('reserved', 'settled', 'released')),
  actual_credits numeric(20,9),
  actual_seconds bigint,
  provider_request_id text UNIQUE,
  inserted_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  finished_at timestamptz,
  CHECK (actual_credits >= 0 AND actual_credits <= credits),
  CHECK (actual_seconds >= 0 AND actual_seconds <= sandbox_seconds)
);
-- next
CREATE INDEX usage_reservations_tenant_session ON public.usage_reservations(tenant_id, session_id);
-- next
CREATE TABLE public.usage_allocations (
  reservation_id uuid NOT NULL REFERENCES public.usage_reservations(id),
  grant_id bigint NOT NULL REFERENCES public.usage_grants(id),
  credits numeric(20,9) NOT NULL CHECK (credits > 0 AND credits <> 'NaN'::numeric),
  PRIMARY KEY (reservation_id, grant_id)
);
-- next
CREATE TABLE public.ledger_entries (
  id bigserial PRIMARY KEY,
  tenant_id uuid NOT NULL REFERENCES public.usage_accounts(tenant_id),
  session_id uuid,
  reservation_id uuid REFERENCES public.usage_reservations(id),
  grant_id bigint REFERENCES public.usage_grants(id),
  kind text NOT NULL CHECK (kind IN ('grant', 'reserve', 'settle', 'release')),
  credits numeric(20,9) NOT NULL,
  sandbox_seconds bigint NOT NULL DEFAULT 0,
  provider_request_id text,
  inserted_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
-- next
CREATE UNIQUE INDEX ledger_entries_reservation_kind ON public.ledger_entries(reservation_id, kind);
-- next
CREATE TABLE public.usage_breaker_days (
  day date PRIMARY KEY,
  tripped_at timestamptz NOT NULL,
  threshold_credits numeric NOT NULL,
  admitted_credits numeric NOT NULL,
  notified_at timestamptz
);
-- next
CREATE FUNCTION public.usage_grant(p_tenant uuid, p_kind text, p_credits numeric,
  p_reference text, p_start timestamptz, p_end timestamptz)
RETURNS jsonb LANGUAGE plpgsql SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE a public.usage_accounts; g public.usage_grants; v_id bigint; v_cap numeric;
BEGIN
  SELECT * INTO a FROM public.usage_accounts WHERE tenant_id = p_tenant FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('error', 'account_not_found'); END IF;
  SELECT * INTO g FROM public.usage_grants WHERE tenant_id = p_tenant AND reference = p_reference;
  IF FOUND THEN
    IF (g.kind, g.credits, g.starts_at, g.expires_at) IS DISTINCT FROM (p_kind, p_credits, p_start, p_end) THEN
      RETURN jsonb_build_object('error', 'idempotency_conflict');
    END IF;
    RETURN jsonb_build_object('id', g.id);
  END IF;
  IF p_kind IS NULL OR p_kind NOT IN ('allowance', 'top_up', 'fit', 'trial') OR
     p_credits IS NULL OR p_credits::text IN ('NaN', 'Infinity', '-Infinity') OR p_credits <= 0 OR p_credits <> round(p_credits, 9) OR
     p_reference IS NULL OR length(p_reference) NOT BETWEEN 1 AND 200 OR
     p_start IS NULL OR p_end IS NULL OR p_end <= p_start THEN
    RETURN jsonb_build_object('error', 'invalid_grant');
  END IF;
  IF p_kind = 'top_up' THEN
    IF a.plan NOT IN ('credits', 'pro') OR p_end <> p_start + interval '12 months' THEN
      RETURN jsonb_build_object('error', 'invalid_top_up');
    END IF;
  ELSE
    v_cap := CASE p_kind WHEN 'allowance' THEN CASE WHEN a.plan = 'pro' THEN 750 ELSE 0 END
      WHEN 'trial' THEN CASE WHEN a.plan = 'trial' THEN 15 ELSE 0 END
      WHEN 'fit' THEN CASE WHEN a.plan = 'pro' THEN 50 ELSE 0 END END;
    IF p_start <> a.period_start OR p_end <> a.period_end OR
       p_credits + COALESCE((SELECT sum(credits) FROM public.usage_grants WHERE tenant_id = p_tenant
       AND kind = p_kind AND (p_kind = 'trial' OR starts_at = p_start)), 0) > v_cap THEN
      RETURN jsonb_build_object('error', 'grant_cap');
    END IF;
  END IF;
  INSERT INTO public.usage_grants(tenant_id, kind, reference, credits, remaining, starts_at, expires_at)
    VALUES (p_tenant, p_kind, p_reference, p_credits, p_credits, p_start, p_end) RETURNING id INTO v_id;
  INSERT INTO public.ledger_entries(tenant_id, grant_id, kind, credits) VALUES (p_tenant, v_id, 'grant', p_credits);
  IF p_kind = 'top_up' THEN
    INSERT INTO public.usage_grants(tenant_id, kind, reference, credits, remaining, starts_at, expires_at)
      VALUES (p_tenant, 'pack_fit', 'fit:' || p_reference, round(p_credits / 10, 9), round(p_credits / 10, 9), p_start, p_end)
      RETURNING id INTO v_id;
    INSERT INTO public.ledger_entries(tenant_id, grant_id, kind, credits) VALUES (p_tenant, v_id, 'grant', round(p_credits / 10, 9));
    SELECT id INTO v_id FROM public.usage_grants WHERE tenant_id = p_tenant AND reference = p_reference;
  END IF;
  RETURN jsonb_build_object('id', v_id);
END $$;
-- next
CREATE FUNCTION public.reserve(p_tenant uuid, p_session uuid, p_id uuid,
  p_credits numeric, p_seconds bigint, p_fit boolean)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE a public.usage_accounts; r public.usage_reservations; g public.usage_grants;
  v_now timestamptz; v_day date; v_available numeric; v_left numeric; v_take numeric;
  v_threshold numeric; v_spend numeric; v_session public.usage_sessions;
BEGIN
  IF p_id IS NULL OR p_session IS NULL OR p_fit IS NULL OR p_seconds IS NULL OR p_seconds < 0 OR
     p_credits IS NULL OR p_credits::text IN ('NaN', 'Infinity', '-Infinity') OR p_credits <= 0 OR p_credits <> round(p_credits, 9) OR
     p_credits < ceil(p_seconds * 0.09874 / 3600 / 0.04 * 1000000000) / 1000000000 THEN
    RETURN jsonb_build_object('error', 'invalid_reservation');
  END IF;
  SELECT * INTO a FROM public.usage_accounts WHERE tenant_id = p_tenant FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('error', 'account_not_found'); END IF;
  v_now := clock_timestamp();
  SELECT * INTO r FROM public.usage_reservations WHERE id = p_id;
  IF FOUND THEN
    IF (r.tenant_id, r.session_id, r.credits, r.sandbox_seconds, r.fit) IS DISTINCT FROM
       (p_tenant, p_session, p_credits, p_seconds, p_fit) THEN
      RETURN jsonb_build_object('error', 'idempotency_conflict');
    END IF;
    RETURN jsonb_build_object('id', r.id, 'state', r.state);
  END IF;
  IF a.plan = 'credits' AND v_now >= a.period_end THEN
    WHILE v_now >= a.period_end LOOP
      a.period_start := a.period_end;
      a.period_end := a.period_end + interval '1 month';
    END LOOP;
    UPDATE public.usage_accounts SET period_start = a.period_start, period_end = a.period_end
      WHERE tenant_id = p_tenant;
  END IF;
  IF a.plan = 'free' OR v_now < a.period_start OR v_now >= a.period_end THEN
    RETURN jsonb_build_object('error', 'read_only');
  END IF;
  IF p_credits + COALESCE((SELECT sum(CASE state WHEN 'reserved' THEN credits WHEN 'settled' THEN actual_credits ELSE 0 END)
    FROM public.usage_reservations WHERE session_id = p_session), 0) > 75 THEN
    RETURN jsonb_build_object('error', 'session_ceiling');
  END IF;
  SELECT * INTO v_session FROM public.usage_sessions WHERE id = p_session;
  IF FOUND AND (v_session.tenant_id <> p_tenant OR NOT v_session.active) THEN
    RETURN jsonb_build_object('error', 'inactive_session');
  END IF;
  IF NOT FOUND AND (SELECT count(*) FROM public.usage_sessions WHERE tenant_id = p_tenant AND active) >= a.concurrency_limit THEN
    RETURN jsonb_build_object('error', 'concurrency_cap');
  END IF;
  IF p_seconds + COALESCE((SELECT sum(CASE state WHEN 'reserved' THEN sandbox_seconds WHEN 'settled' THEN actual_seconds ELSE 0 END)
    FROM public.usage_reservations WHERE tenant_id = p_tenant AND (state = 'reserved' OR (state = 'settled' AND finished_at >= a.period_start))), 0) > a.sandbox_limit_seconds THEN
    RETURN jsonb_build_object('error', 'sandbox_cap');
  END IF;
  SELECT COALESCE(sum(remaining), 0) INTO v_available FROM public.usage_grants WHERE tenant_id = p_tenant
    AND starts_at <= v_now AND expires_at > v_now AND ((kind IN ('fit', 'pack_fit')) = p_fit);
  IF v_available < p_credits THEN RETURN jsonb_build_object('error', 'insufficient_credits'); END IF;
  v_day := (v_now AT TIME ZONE 'UTC')::date;
  PERFORM pg_advisory_xact_lock(190020);
  SELECT round(COALESCE(sum(paid_grant.credits / (extract(epoch FROM (paid_grant.expires_at - paid_grant.starts_at)) / 86400)), 0) * 3, 9)
    INTO v_threshold FROM public.usage_grants paid_grant JOIN public.usage_accounts paid_account USING (tenant_id)
    WHERE paid_account.plan IN ('pro', 'credits') AND paid_grant.kind <> 'trial' AND paid_grant.starts_at <= v_now AND paid_grant.expires_at > v_now;
  SELECT COALESCE(sum(CASE WHEN state = 'reserved' THEN credits ELSE actual_credits END), 0)
    INTO v_spend FROM public.usage_reservations WHERE state = 'reserved' OR
    (state = 'settled' AND (finished_at AT TIME ZONE 'UTC')::date = v_day);
  IF v_spend + p_credits >= v_threshold THEN
    INSERT INTO public.usage_breaker_days(day, tripped_at, threshold_credits, admitted_credits)
      VALUES (v_day, v_now, v_threshold, v_spend + p_credits) ON CONFLICT DO NOTHING;
    IF FOUND THEN
      INSERT INTO public.oban_jobs(worker, queue, args)
        VALUES ('Clay.Usage.BreakerPage', 'default', jsonb_build_object('day', v_day));
    END IF;
  END IF;
  IF a.plan = 'trial' AND EXISTS (SELECT 1 FROM public.usage_breaker_days WHERE day = v_day) THEN
    RETURN jsonb_build_object('error', 'breaker_open');
  END IF;
  INSERT INTO public.usage_sessions(id, tenant_id) VALUES (p_session, p_tenant) ON CONFLICT DO NOTHING;
  IF NOT EXISTS (SELECT 1 FROM public.usage_sessions WHERE id = p_session AND tenant_id = p_tenant AND active) THEN
    RETURN jsonb_build_object('error', 'inactive_session');
  END IF;
  INSERT INTO public.usage_reservations(id, tenant_id, session_id, credits, sandbox_seconds, fit)
    VALUES (p_id, p_tenant, p_session, p_credits, p_seconds, p_fit);
  v_left := p_credits;
  FOR g IN SELECT * FROM public.usage_grants WHERE tenant_id = p_tenant AND starts_at <= v_now
    AND expires_at > v_now AND remaining > 0 AND ((kind IN ('fit', 'pack_fit')) = p_fit)
    ORDER BY CASE WHEN kind IN ('allowance', 'fit') THEN 0 ELSE 1 END, expires_at, id FOR UPDATE LOOP
    v_take := least(v_left, g.remaining);
    UPDATE public.usage_grants SET remaining = remaining - v_take WHERE id = g.id;
    INSERT INTO public.usage_allocations VALUES (p_id, g.id, v_take);
    v_left := v_left - v_take;
    EXIT WHEN v_left = 0;
  END LOOP;
  INSERT INTO public.ledger_entries(tenant_id, session_id, reservation_id, kind, credits)
    VALUES (p_tenant, p_session, p_id, 'reserve', -p_credits);
  RETURN jsonb_build_object('id', p_id, 'state', 'reserved');
END $$;
-- next
CREATE FUNCTION public.settle(p_tenant uuid, p_id uuid, p_actual numeric, p_seconds bigint, p_provider text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE r public.usage_reservations; allocation record; v_left numeric; v_used numeric;
BEGIN
  PERFORM 1 FROM public.usage_accounts WHERE tenant_id = p_tenant FOR UPDATE;
  SELECT * INTO r FROM public.usage_reservations WHERE id = p_id AND tenant_id = p_tenant FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('error', 'reservation_not_found'); END IF;
  IF r.state = 'settled' THEN
    IF (r.actual_credits, r.actual_seconds, r.provider_request_id) IS DISTINCT FROM (p_actual, p_seconds, p_provider) THEN
      RETURN jsonb_build_object('error', 'idempotency_conflict');
    END IF;
    RETURN jsonb_build_object('id', p_id, 'state', 'settled');
  END IF;
  IF r.state <> 'reserved' THEN RETURN jsonb_build_object('error', 'reservation_finished'); END IF;
  IF p_actual IS NULL OR p_actual::text IN ('NaN', 'Infinity', '-Infinity') OR p_actual < 0 OR p_actual > r.credits OR p_actual <> round(p_actual, 9) OR
     p_seconds IS NULL OR p_seconds < 0 OR p_seconds > r.sandbox_seconds OR
     p_actual < ceil(p_seconds * 0.09874 / 3600 / 0.04 * 1000000000) / 1000000000 OR
     (p_provider IS NOT NULL AND length(p_provider) NOT BETWEEN 1 AND 200) THEN
    RETURN jsonb_build_object('error', 'invalid_settlement');
  END IF;
  PERFORM pg_advisory_xact_lock(190020);
  IF p_provider IS NOT NULL AND EXISTS (SELECT 1 FROM public.usage_reservations WHERE provider_request_id = p_provider) THEN
    RETURN jsonb_build_object('error', 'provider_request_conflict');
  END IF;
  v_left := p_actual;
  FOR allocation IN SELECT x.*, g.kind, g.expires_at FROM public.usage_allocations x
    JOIN public.usage_grants g ON g.id = x.grant_id WHERE reservation_id = p_id
    ORDER BY CASE WHEN g.kind IN ('allowance', 'fit') THEN 0 ELSE 1 END, g.expires_at, g.id LOOP
    v_used := least(v_left, allocation.credits);
    UPDATE public.usage_grants SET remaining = remaining + allocation.credits - v_used WHERE id = allocation.grant_id;
    v_left := v_left - v_used;
  END LOOP;
  UPDATE public.usage_reservations SET state = 'settled', actual_credits = p_actual, actual_seconds = p_seconds,
    provider_request_id = p_provider, finished_at = clock_timestamp() WHERE id = p_id;
  INSERT INTO public.ledger_entries(tenant_id, session_id, reservation_id, kind, credits, sandbox_seconds, provider_request_id)
    VALUES (p_tenant, r.session_id, p_id, 'settle', r.credits - p_actual, p_seconds, p_provider);
  RETURN jsonb_build_object('id', p_id, 'state', 'settled');
END $$;
-- next
CREATE FUNCTION public.release(p_tenant uuid, p_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE r public.usage_reservations; allocation record;
BEGIN
  PERFORM 1 FROM public.usage_accounts WHERE tenant_id = p_tenant FOR UPDATE;
  SELECT * INTO r FROM public.usage_reservations WHERE id = p_id AND tenant_id = p_tenant FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('error', 'reservation_not_found'); END IF;
  IF r.state = 'released' THEN RETURN jsonb_build_object('id', p_id, 'state', 'released'); END IF;
  IF r.state <> 'reserved' THEN RETURN jsonb_build_object('error', 'reservation_finished'); END IF;
  PERFORM pg_advisory_xact_lock(190020);
  FOR allocation IN SELECT * FROM public.usage_allocations WHERE reservation_id = p_id LOOP
    UPDATE public.usage_grants SET remaining = remaining + allocation.credits WHERE id = allocation.grant_id;
  END LOOP;
  UPDATE public.usage_reservations SET state = 'released', finished_at = clock_timestamp() WHERE id = p_id;
  INSERT INTO public.ledger_entries(tenant_id, session_id, reservation_id, kind, credits)
    VALUES (p_tenant, r.session_id, p_id, 'release', r.credits);
  RETURN jsonb_build_object('id', p_id, 'state', 'released');
END $$;
-- next
CREATE FUNCTION public.usage_resource(p_tenant uuid, p_kind text, p_key text, p_amount bigint)
RETURNS jsonb LANGUAGE plpgsql SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE a public.usage_accounts; v_total bigint; v_old bigint;
BEGIN
  SELECT * INTO a FROM public.usage_accounts WHERE tenant_id = p_tenant FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('error', 'account_not_found'); END IF;
  IF p_kind IS NULL OR p_kind NOT IN ('project', 'current_bytes', 'retained_bytes') OR p_key IS NULL OR
    length(p_key) NOT BETWEEN 1 AND 200 OR p_amount IS NULL OR p_amount < 0 OR
    (p_kind = 'project' AND p_amount NOT IN (0, 1)) THEN
    RETURN jsonb_build_object('error', 'invalid_resource');
  END IF;
  SELECT COALESCE(sum(amount), 0) INTO v_total FROM public.usage_resources WHERE tenant_id = p_tenant
    AND ((kind = 'project') = (p_kind = 'project'));
  SELECT amount INTO v_old FROM public.usage_resources WHERE tenant_id = p_tenant AND kind = p_kind AND key = p_key;
  IF v_total - COALESCE(v_old, 0) + p_amount > (CASE WHEN p_kind = 'project' THEN a.project_limit ELSE a.storage_limit_bytes END) THEN
    RETURN jsonb_build_object('error', CASE WHEN p_kind = 'project' THEN 'project_cap' ELSE 'storage_cap' END);
  END IF;
  INSERT INTO public.usage_resources VALUES (p_tenant, p_kind, p_key, p_amount)
    ON CONFLICT (tenant_id, kind, key) DO UPDATE SET amount = excluded.amount;
  RETURN jsonb_build_object('amount', p_amount);
END $$;
-- next
REVOKE ALL ON FUNCTION public.reserve(uuid, uuid, uuid, numeric, bigint, boolean),
  public.settle(uuid, uuid, numeric, bigint, text), public.release(uuid, uuid),
  public.usage_resource(uuid, text, text, bigint),
  public.usage_grant(uuid, text, numeric, text, timestamptz, timestamptz) FROM PUBLIC;
