CREATE FUNCTION public.append_worker_event(session uuid, sequence bigint, event_kind text, body text) RETURNS bigint
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public'
    AS $_$
DECLARE current_seq bigint; ack bigint; command bigint; event_body jsonb;
BEGIN
  IF body IS NULL OR octet_length(body) > 65536 THEN
    RAISE EXCEPTION 'invalid_payload' USING ERRCODE = 'P0001';
  END IF;
  BEGIN
    event_body := body::jsonb;
  EXCEPTION WHEN untranslatable_character OR invalid_text_representation THEN
    RAISE EXCEPTION 'invalid_payload' USING ERRCODE = 'P0001';
  END;
  IF jsonb_typeof(event_body) <> 'object' THEN
    RAISE EXCEPTION 'invalid_payload' USING ERRCODE = 'P0001';
  END IF;
  SELECT worker_event_seq, worker_command_ack INTO current_seq, ack
  FROM public.sessions WHERE id = session AND state = 'active'
    AND lease_expires_at AT TIME ZONE 'UTC' > clock_timestamp() FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'inactive_session' USING ERRCODE = 'P0001'; END IF;
  IF sequence <= current_seq THEN
    IF EXISTS (SELECT 1 FROM public.worker_events WHERE session_id = session
               AND seq = sequence AND kind = event_kind AND payload = event_body) THEN
      RETURN sequence;
    END IF;
    RAISE EXCEPTION 'sequence_conflict' USING ERRCODE = 'P0001';
  END IF;
  IF sequence <> current_seq + 1 THEN
    RAISE EXCEPTION 'sequence_gap' USING ERRCODE = 'P0001';
  END IF;
  IF event_kind = 'command_ack' THEN
    IF jsonb_typeof(event_body->'command_seq') IS DISTINCT FROM 'number'
       OR (event_body->>'command_seq') !~ '^[1-9][0-9]*$' THEN
      RAISE EXCEPTION 'invalid_command_ack' USING ERRCODE = 'P0001';
    END IF;
    command := (event_body->>'command_seq')::bigint;
    IF command <> ack + 1 OR NOT EXISTS (
      SELECT 1 FROM public.worker_commands WHERE session_id = session AND seq = command
    ) THEN RAISE EXCEPTION 'invalid_command_ack' USING ERRCODE = 'P0001'; END IF;
    UPDATE public.sessions SET worker_command_ack = command WHERE id = session;
  END IF;
  INSERT INTO public.worker_events(session_id, seq, kind, payload, inserted_at)
  VALUES (session, sequence, event_kind, event_body, clock_timestamp() AT TIME ZONE 'UTC');
  UPDATE public.sessions SET worker_event_seq = sequence WHERE id = session;
  PERFORM pg_notify('worker_events', session::text);
  RETURN sequence;
END
$_$;
-- next
CREATE FUNCTION public.clear_sealed_credential() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'public'
    AS $$
BEGIN
  NEW.sealed_credential := NULL;
  RETURN NEW;
END $$;
-- next
CREATE FUNCTION public.consume_bootstrap(token_hash bytea, peer_ip text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public'
    AS $$
DECLARE session_id uuid;
BEGIN
  IF peer_ip IS NULL OR octet_length(token_hash) <> 32 THEN RETURN NULL; END IF;
  UPDATE public.sessions
  SET source_ip = host(peer_ip::inet),
      bootstrap_consumed_at = clock_timestamp() AT TIME ZONE 'UTC'
  WHERE bootstrap_token_hash = token_hash AND bootstrap_consumed_at IS NULL
    AND bootstrap_expires_at AT TIME ZONE 'UTC' > clock_timestamp()
    AND state = 'active' AND lease_expires_at AT TIME ZONE 'UTC' > clock_timestamp()
  RETURNING id INTO session_id;
  IF NOT FOUND THEN RETURN NULL; END IF;
  RETURN public.session_state(session_id);
END $$;
-- next
CREATE FUNCTION public.notify_worker_command() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'public'
    AS $$
BEGIN
  PERFORM pg_notify('worker_commands', NEW.session_id::text);
  RETURN NEW;
END
$$;
-- next
CREATE FUNCTION public.record_screen_decision(request uuid, evidence jsonb) RETURNS bigint
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public'
    AS $$
DECLARE s public.sessions; decision_id bigint;
BEGIN
  SELECT sessions.* INTO STRICT s FROM public.sessions
  JOIN public.usage_reservations r ON r.session_id = sessions.id WHERE r.id = request
  FOR UPDATE OF sessions;

  INSERT INTO public.screen_decisions (
    project_slug, session_id, request_id, source, text, image_count, mode, account_kind,
    categories, providers, action, review_required, checks_finished, inserted_at
  ) VALUES (
    s.project_id::text, s.id, request, 'gateway', evidence->>'text', (evidence->>'image_count')::integer,
    evidence->>'mode', evidence->>'account_kind', evidence->'categories', evidence->'providers',
    evidence->>'action', (evidence->>'review_required')::boolean,
    coalesce((evidence->>'checks_finished')::boolean, false), clock_timestamp() AT TIME ZONE 'UTC'
  ) ON CONFLICT (request_id) DO UPDATE SET
    categories = EXCLUDED.categories, providers = EXCLUDED.providers,
    action = EXCLUDED.action, review_required = EXCLUDED.review_required,
    checks_finished = EXCLUDED.checks_finished
  RETURNING id INTO decision_id;

  IF evidence->>'action' IN ('block', 'hold') THEN
    UPDATE public.sessions SET state = 'quarantined', updated_at = clock_timestamp() AT TIME ZONE 'UTC'
    WHERE id = s.id AND state = 'active';
    PERFORM pg_notify('gateway_screening', s.project_id::text);
  END IF;
  IF (evidence->>'complete')::boolean THEN
    UPDATE public.sessions SET screened_policy_hash = evidence->>'policy_hash', screened_input_hashes = ARRAY(
      SELECT jsonb_array_elements_text(evidence->'hashes')
    ) WHERE id = s.id;
  END IF;
  RETURN decision_id;
END $$;
-- next
CREATE FUNCTION public.release(p_tenant uuid, p_id uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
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
CREATE FUNCTION public.reserve(p_tenant uuid, p_session uuid, p_id uuid, p_credits numeric, p_seconds bigint, p_fit boolean) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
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
  IF a.plan = 'pro' AND v_now >= a.period_end THEN
    SELECT * INTO g FROM public.usage_grants
      WHERE tenant_id = p_tenant AND kind = 'allowance' AND reference LIKE 'invoice:%'
        AND starts_at <= v_now AND expires_at > v_now
      ORDER BY starts_at DESC LIMIT 1;
    IF FOUND THEN
      a.period_start := g.starts_at;
      a.period_end := g.expires_at;
      UPDATE public.usage_accounts SET period_start = a.period_start, period_end = a.period_end
        WHERE tenant_id = p_tenant;
    END IF;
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
CREATE FUNCTION public.screen_request(request uuid) RETURNS jsonb
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public'
    AS $$
  SELECT jsonb_build_object(
    'hashes', s.screened_input_hashes,
    'policy_hash', s.screened_policy_hash,
    'mode', coalesce(p.gateway_mode, 'shadow'),
    'fail_closed', coalesce(p.fail_closed, ARRAY['prohibited_weapons', 'sexual_content_involving_minors']),
    'account_kind', CASE WHEN EXISTS (
      SELECT FROM public.billing_founders f WHERE f.tenant_id = s.tenant_id AND f.paid
    ) THEN 'founder' ELSE 'trial' END
  ) FROM public.usage_reservations r JOIN public.sessions s ON s.id = r.session_id
  LEFT JOIN public.screening_policies p ON p.id = 1 WHERE r.id = request
$$;
-- next
CREATE FUNCTION public.session_credential(session uuid) RETURNS bytea
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public'
    AS $$
  SELECT sealed_credential FROM public.sessions
  WHERE id = session AND state = 'active' AND payer <> 'clay'
    AND lease_expires_at AT TIME ZONE 'UTC' > clock_timestamp()
$$;
-- next
CREATE FUNCTION public.session_state(session uuid) RETURNS jsonb
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public'
    AS $$
  SELECT jsonb_build_object(
    'tenant_id', tenant_id, 'project_id', project_id, 'session_id', id,
    'task_arn', task_arn, 'source_ip', source_ip,
    'expires_at', extract(epoch FROM lease_expires_at)::bigint,
    'reservation_id', reservation_id, 'image_digest', image_digest,
    'tool_profile', tool_profile, 'event_seq', worker_event_seq,
    'command_ack', worker_command_ack , 'payer', payer, 'model', model, 'max_request_credits', max_request_credits
  ) FROM public.sessions
  WHERE id = session AND state = 'active'
    AND lease_expires_at AT TIME ZONE 'UTC' > clock_timestamp()
$$;
-- next
CREATE FUNCTION public.settle(p_tenant uuid, p_id uuid, p_actual numeric, p_seconds bigint, p_provider text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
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
CREATE FUNCTION public.usage_grant(p_tenant uuid, p_kind text, p_credits numeric, p_reference text, p_start timestamp with time zone, p_end timestamp with time zone) RETURNS jsonb
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE a public.usage_accounts; g public.usage_grants; v_id bigint; v_cap numeric;
BEGIN
  SELECT * INTO a FROM public.usage_accounts WHERE tenant_id = p_tenant FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('error', 'account_not_found'); END IF;
  IF p_reference IS NULL OR length(p_reference) NOT BETWEEN 1 AND 200 OR
     p_reference LIKE 'fit:%' OR (p_kind = 'top_up' AND length(p_reference) > 196) THEN
    RETURN jsonb_build_object('error', 'invalid_grant');
  END IF;
  SELECT * INTO g FROM public.usage_grants WHERE tenant_id = p_tenant AND reference = p_reference;
  IF p_kind = 'top_up' AND p_start IS NULL AND p_end IS NULL THEN
    p_start := COALESCE(g.starts_at, clock_timestamp());
    p_end := p_start + interval '12 months';
  END IF;
  IF g.id IS NOT NULL THEN
    IF (g.kind, g.credits, g.starts_at, g.expires_at) IS DISTINCT FROM (p_kind, p_credits, p_start, p_end) THEN
      RETURN jsonb_build_object('error', 'idempotency_conflict');
    END IF;
    RETURN jsonb_build_object('id', g.id);
  END IF;
  IF p_kind IS NULL OR p_kind NOT IN ('allowance', 'top_up', 'fit', 'trial') OR
     p_credits IS NULL OR p_credits::text IN ('NaN', 'Infinity', '-Infinity') OR p_credits <= 0 OR p_credits <> round(p_credits, 9) OR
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
CREATE FUNCTION public.usage_resource(p_tenant uuid, p_kind text, p_key text, p_amount bigint) RETURNS jsonb
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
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
  IF p_amount > COALESCE(v_old, 0) AND
     v_total - COALESCE(v_old, 0) + p_amount > (CASE WHEN p_kind = 'project' THEN a.project_limit ELSE a.storage_limit_bytes END) THEN
    RETURN jsonb_build_object('error', CASE WHEN p_kind = 'project' THEN 'project_cap' ELSE 'storage_cap' END);
  END IF;
  INSERT INTO public.usage_resources VALUES (p_tenant, p_kind, p_key, p_amount)
    ON CONFLICT (tenant_id, kind, key) DO UPDATE SET amount = excluded.amount;
  RETURN jsonb_build_object('amount', p_amount);
END $$;
-- next
CREATE TABLE public.billing_checkouts (
    id uuid NOT NULL,
    tenant_id uuid NOT NULL,
    offer_key text NOT NULL,
    offer jsonb NOT NULL,
    stripe_id text,
    state text DEFAULT 'pending'::text NOT NULL,
    expires_at timestamp without time zone NOT NULL
);
-- next
CREATE TABLE public.billing_customers (
    tenant_id uuid NOT NULL,
    stripe_id text NOT NULL,
    current_subscription_id text
);
-- next
CREATE TABLE public.billing_events (
    id text NOT NULL,
    type text NOT NULL,
    created bigint NOT NULL
);
-- next
CREATE TABLE public.billing_founders (
    id bigint NOT NULL,
    tenant_id uuid NOT NULL,
    offer_key text NOT NULL,
    checkout_id uuid,
    invited_at timestamp without time zone NOT NULL,
    starts_at timestamp without time zone NOT NULL,
    first_login_at timestamp without time zone,
    paid boolean DEFAULT false NOT NULL,
    reserved_until timestamp without time zone
);
-- next
CREATE SEQUENCE public.billing_founders_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;
-- next
ALTER SEQUENCE public.billing_founders_id_seq OWNED BY public.billing_founders.id;
-- next
CREATE TABLE public.billing_invoices (
    id text NOT NULL,
    tenant_id uuid NOT NULL,
    subscription_id text NOT NULL,
    period_start timestamp without time zone NOT NULL,
    period_end timestamp without time zone NOT NULL,
    service_start timestamp without time zone NOT NULL,
    service_end timestamp without time zone NOT NULL,
    anchor timestamp without time zone NOT NULL,
    founder_first boolean DEFAULT false NOT NULL
);
-- next
CREATE TABLE public.billing_trial_markers (
    key text NOT NULL,
    trial_id uuid,
    inserted_at timestamp without time zone NOT NULL
);
-- next
CREATE TABLE public.billing_trials (
    id uuid NOT NULL,
    tenant_id uuid NOT NULL,
    ip_hash text,
    state text DEFAULT 'pending'::text NOT NULL,
    reason text,
    terms jsonb NOT NULL,
    stripe_session_id text,
    risk_score integer,
    waitlisted_at timestamp without time zone,
    starts_at timestamp without time zone,
    ends_at timestamp without time zone,
    inserted_at timestamp without time zone NOT NULL,
    updated_at timestamp without time zone NOT NULL,
    device_hash text,
    CONSTRAINT billing_trials_active_period CHECK (((state <> 'active'::text) OR ((starts_at IS NOT NULL) AND (ends_at > starts_at)))),
    CONSTRAINT billing_trials_state CHECK ((state = ANY (ARRAY['pending'::text, 'verification_required'::text, 'waitlisted'::text, 'active'::text, 'refused'::text])))
);
-- next
CREATE TABLE public.byo_credentials (
    tenant_id uuid NOT NULL,
    provider text NOT NULL,
    ciphertext bytea NOT NULL,
    wrapped_key bytea NOT NULL,
    kms_key_id text NOT NULL,
    connected_by uuid,
    inserted_at timestamp without time zone NOT NULL,
    updated_at timestamp without time zone NOT NULL,
    CONSTRAINT byo_credentials_provider CHECK ((provider = 'openrouter'::text))
);
-- next
CREATE TABLE public.checkpoints (
    id bigint NOT NULL,
    project_id uuid NOT NULL,
    version bigint NOT NULL,
    sha256 text NOT NULL,
    size bigint NOT NULL,
    inserted_at timestamp without time zone NOT NULL,
    CONSTRAINT checkpoint_size_positive CHECK ((size > 0))
);
-- next
CREATE SEQUENCE public.checkpoints_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;
-- next
ALTER SEQUENCE public.checkpoints_id_seq OWNED BY public.checkpoints.id;
-- next
CREATE TABLE public.fit_claims (
    id uuid NOT NULL,
    tenant_id uuid NOT NULL,
    project_id uuid,
    part_id text NOT NULL,
    photo text NOT NULL,
    photo_sha256 text NOT NULL,
    paper text NOT NULL,
    reservation_ids uuid[] DEFAULT ARRAY[]::uuid[] NOT NULL,
    revision integer,
    credits numeric(20,9) DEFAULT 0 NOT NULL,
    settled_at timestamp without time zone,
    inserted_at timestamp without time zone NOT NULL,
    updated_at timestamp without time zone NOT NULL,
    checked_turn_at timestamp without time zone,
    tree jsonb,
    CONSTRAINT fit_claims_credits_check CHECK ((credits >= (0)::numeric))
);
-- next
CREATE TABLE public.ledger_entries (
    id bigint NOT NULL,
    tenant_id uuid NOT NULL,
    session_id uuid,
    reservation_id uuid,
    grant_id bigint,
    kind text NOT NULL,
    credits numeric(20,9) NOT NULL,
    sandbox_seconds bigint DEFAULT 0 NOT NULL,
    provider_request_id text,
    inserted_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    CONSTRAINT ledger_entries_kind_check CHECK ((kind = ANY (ARRAY['grant'::text, 'reserve'::text, 'settle'::text, 'release'::text, 'fit_claim'::text])))
);
-- next
CREATE SEQUENCE public.ledger_entries_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;
-- next
ALTER SEQUENCE public.ledger_entries_id_seq OWNED BY public.ledger_entries.id;
-- next
CREATE TABLE public.private_chat_entries (
    id text NOT NULL,
    project_slug text NOT NULL,
    entry jsonb NOT NULL,
    legal_hold boolean DEFAULT false NOT NULL,
    hold_reason text
);
-- next
CREATE TABLE public.project_mirrors (
    project_id uuid NOT NULL,
    bytes bigint NOT NULL,
    opened_at timestamp without time zone NOT NULL
);
-- next
CREATE TABLE public.reservations (
    id bigint NOT NULL,
    email character varying(255) NOT NULL,
    inserted_at timestamp(0) without time zone NOT NULL,
    updated_at timestamp(0) without time zone NOT NULL
);
-- next
CREATE SEQUENCE public.reservations_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;
-- next
ALTER SEQUENCE public.reservations_id_seq OWNED BY public.reservations.id;
-- next
CREATE TABLE public.sandbox_attempts (
    id uuid NOT NULL,
    user_id uuid NOT NULL,
    tenant_id uuid NOT NULL,
    project_id uuid NOT NULL,
    session_id uuid NOT NULL,
    reservation_id uuid NOT NULL,
    kind text NOT NULL,
    speculative boolean DEFAULT false NOT NULL,
    adapter text NOT NULL,
    image_digest text NOT NULL,
    request jsonb NOT NULL,
    bootstrap_ciphertext bytea NOT NULL,
    bootstrap_hash bytea NOT NULL,
    bootstrap_consumed_at timestamp without time zone,
    state text NOT NULL,
    task_ids text[] DEFAULT ARRAY[]::text[] NOT NULL,
    stop_requested_at timestamp without time zone,
    lease_expires_at timestamp(0) without time zone NOT NULL,
    last_activity_at timestamp without time zone NOT NULL,
    launched_at timestamp without time zone,
    terminal_at timestamp without time zone,
    inserted_at timestamp without time zone NOT NULL,
    updated_at timestamp without time zone NOT NULL,
    CONSTRAINT sandbox_attempts_state CHECK (((state = ANY (ARRAY['admitted'::text, 'launch_unknown'::text, 'running'::text, 'stopping'::text, 'stopped'::text, 'cancelled'::text])) AND ((state = ANY (ARRAY['stopped'::text, 'cancelled'::text])) = (terminal_at IS NOT NULL)) AND ((state <> 'cancelled'::text) OR ((launched_at IS NULL) AND (cardinality(task_ids) = 0)))))
);
-- next
CREATE TABLE public.sandbox_terminals (
    attempt_id uuid NOT NULL,
    task_ids text[] NOT NULL,
    observed_at timestamp without time zone NOT NULL,
    observations jsonb NOT NULL
);
-- next
CREATE TABLE public.screen_decisions (
    id bigint NOT NULL,
    project_slug text NOT NULL,
    message_id text,
    text text NOT NULL,
    mode text NOT NULL,
    account_kind text NOT NULL,
    categories jsonb NOT NULL,
    providers jsonb NOT NULL,
    action text NOT NULL,
    review_required boolean NOT NULL,
    review_label text,
    reviewed_at timestamp without time zone,
    inserted_at timestamp without time zone NOT NULL,
    legal_hold boolean DEFAULT false NOT NULL,
    hold_reason text,
    session_id uuid,
    request_id uuid,
    source text DEFAULT 'chat'::text NOT NULL,
    image_count integer DEFAULT 0 NOT NULL,
    review_requested_at timestamp without time zone,
    released_at timestamp without time zone,
    checks_finished boolean DEFAULT true NOT NULL,
    CONSTRAINT release_needs_a_stopped_request CHECK (((released_at IS NULL) OR (action = ANY (ARRAY['hold'::text, 'block'::text])))),
    CONSTRAINT valid_action CHECK ((action = ANY (ARRAY['allow'::text, 'hold'::text, 'block'::text]))),
    CONSTRAINT valid_mode CHECK ((mode = ANY (ARRAY['shadow'::text, 'enforce'::text]))),
    CONSTRAINT valid_review_label CHECK ((review_label = ANY (ARRAY['safe'::text, 'unsafe'::text, 'uncertain'::text])))
);
-- next
CREATE SEQUENCE public.screen_decisions_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;
-- next
ALTER SEQUENCE public.screen_decisions_id_seq OWNED BY public.screen_decisions.id;
-- next
CREATE TABLE public.screening_audit_events (
    id bigint NOT NULL,
    action text NOT NULL,
    decision_id bigint,
    session_id uuid,
    user_id uuid,
    detail jsonb DEFAULT '{}'::jsonb NOT NULL,
    inserted_at timestamp without time zone NOT NULL,
    CONSTRAINT known_action CHECK ((action = ANY (ARRAY['release_session'::text, 'policy'::text])))
);
-- next
CREATE SEQUENCE public.screening_audit_events_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;
-- next
ALTER SEQUENCE public.screening_audit_events_id_seq OWNED BY public.screening_audit_events.id;
-- next
CREATE TABLE public.screening_policies (
    id integer NOT NULL,
    mode text DEFAULT 'shadow'::text NOT NULL,
    fail_closed text[] DEFAULT ARRAY['prohibited_weapons'::text, 'sexual_content_involving_minors'::text] NOT NULL,
    inserted_at timestamp without time zone NOT NULL,
    updated_at timestamp without time zone NOT NULL,
    gateway_mode text DEFAULT 'shadow'::text NOT NULL,
    CONSTRAINT mandatory_categories CHECK ((fail_closed @> ARRAY['prohibited_weapons'::text, 'sexual_content_involving_minors'::text])),
    CONSTRAINT singleton CHECK ((id = 1)),
    CONSTRAINT valid_gateway_mode CHECK ((gateway_mode = ANY (ARRAY['shadow'::text, 'enforce'::text]))),
    CONSTRAINT valid_mode CHECK ((mode = ANY (ARRAY['shadow'::text, 'enforce'::text])))
);
-- next
CREATE TABLE public.sessions (
    id uuid NOT NULL,
    tenant_id uuid NOT NULL,
    project_id uuid NOT NULL,
    reservation_id uuid NOT NULL,
    task_arn text NOT NULL,
    attempt_token uuid NOT NULL,
    source_ip character varying(255),
    image_digest character varying(255) NOT NULL,
    tool_profile character varying(255) NOT NULL,
    lease_expires_at timestamp(0) without time zone NOT NULL,
    state character varying(255) DEFAULT 'active'::character varying NOT NULL,
    inserted_at timestamp(0) without time zone NOT NULL,
    updated_at timestamp(0) without time zone NOT NULL,
    worker_event_seq bigint DEFAULT 0 NOT NULL,
    worker_command_seq bigint DEFAULT 0 NOT NULL,
    worker_command_ack bigint DEFAULT 0 NOT NULL,
    payer text DEFAULT 'clay'::text NOT NULL,
    model text DEFAULT 'gpt-6.1-sol'::text NOT NULL,
    max_request_credits numeric DEFAULT 25 NOT NULL,
    bootstrap_token_hash bytea,
    bootstrap_expires_at timestamp(0) without time zone,
    bootstrap_consumed_at timestamp without time zone,
    screened_input_hashes text[] DEFAULT ARRAY[]::text[] NOT NULL,
    screened_policy_hash text,
    sealed_credential bytea,
    CONSTRAINT sessions_payer_check CHECK ((payer = ANY (ARRAY['clay'::text, 'byo_api_key'::text, 'openrouter'::text, 'chatgpt_plan'::text]))),
    CONSTRAINT sessions_request_credits_check CHECK (((max_request_credits > (0)::numeric) AND (max_request_credits <= (25)::numeric))),
    CONSTRAINT sessions_sealed_credential CHECK (((sealed_credential IS NULL) OR (payer <> 'clay'::text))),
    CONSTRAINT sessions_state_check CHECK (((state)::text = ANY ((ARRAY['active'::character varying, 'inactive'::character varying, 'stopped'::character varying, 'quarantined'::character varying])::text[])))
);
-- next
CREATE TABLE public.subscriptions (
    id text NOT NULL,
    tenant_id uuid NOT NULL,
    checkout_id uuid NOT NULL,
    price_id text NOT NULL,
    status text NOT NULL,
    period_start timestamp without time zone NOT NULL,
    period_end timestamp without time zone NOT NULL,
    cancel_at_period_end boolean DEFAULT false NOT NULL,
    event_created bigint NOT NULL,
    billing_anchor timestamp without time zone,
    renewal_at timestamp without time zone,
    revision bigint DEFAULT 0 NOT NULL
);
-- next
CREATE TABLE public.usage_accounts (
    tenant_id uuid NOT NULL,
    plan text NOT NULL,
    period_start timestamp with time zone NOT NULL,
    period_end timestamp with time zone NOT NULL,
    sandbox_limit_seconds bigint NOT NULL,
    storage_limit_bytes bigint NOT NULL,
    project_limit integer NOT NULL,
    concurrency_limit integer NOT NULL,
    CONSTRAINT usage_accounts_check CHECK ((period_end > period_start)),
    CONSTRAINT usage_accounts_concurrency_limit_check CHECK ((concurrency_limit >= 0)),
    CONSTRAINT usage_accounts_plan_check CHECK ((plan = ANY (ARRAY['free'::text, 'trial'::text, 'credits'::text, 'pro'::text]))),
    CONSTRAINT usage_accounts_project_limit_check CHECK ((project_limit >= 0)),
    CONSTRAINT usage_accounts_sandbox_limit_seconds_check CHECK ((sandbox_limit_seconds >= 0)),
    CONSTRAINT usage_accounts_storage_limit_bytes_check CHECK ((storage_limit_bytes >= 0))
);
-- next
CREATE TABLE public.usage_allocations (
    reservation_id uuid NOT NULL,
    grant_id bigint NOT NULL,
    credits numeric(20,9) NOT NULL,
    CONSTRAINT usage_allocations_credits_check CHECK (((credits > (0)::numeric) AND (credits <> 'NaN'::numeric)))
);
-- next
CREATE TABLE public.usage_breaker_days (
    day date NOT NULL,
    tripped_at timestamp with time zone NOT NULL,
    threshold_credits numeric NOT NULL,
    admitted_credits numeric NOT NULL,
    notified_at timestamp with time zone
);
-- next
CREATE TABLE public.usage_grants (
    id bigint NOT NULL,
    tenant_id uuid NOT NULL,
    kind text NOT NULL,
    reference text NOT NULL,
    credits numeric(20,9) NOT NULL,
    remaining numeric(20,9) NOT NULL,
    starts_at timestamp with time zone NOT NULL,
    expires_at timestamp with time zone NOT NULL,
    CONSTRAINT usage_grants_check CHECK (((remaining >= (0)::numeric) AND (remaining <= credits))),
    CONSTRAINT usage_grants_check1 CHECK ((expires_at > starts_at)),
    CONSTRAINT usage_grants_credits_check CHECK (((credits > (0)::numeric) AND (credits <> 'NaN'::numeric))),
    CONSTRAINT usage_grants_kind_check CHECK ((kind = ANY (ARRAY['allowance'::text, 'top_up'::text, 'fit'::text, 'pack_fit'::text, 'trial'::text]))),
    CONSTRAINT usage_grants_reference_check CHECK (((length(reference) >= 1) AND (length(reference) <= 200)))
);
-- next
CREATE SEQUENCE public.usage_grants_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;
-- next
ALTER SEQUENCE public.usage_grants_id_seq OWNED BY public.usage_grants.id;
-- next
CREATE TABLE public.usage_reservations (
    id uuid NOT NULL,
    tenant_id uuid NOT NULL,
    session_id uuid NOT NULL,
    credits numeric(20,9) NOT NULL,
    sandbox_seconds bigint NOT NULL,
    fit boolean NOT NULL,
    state text DEFAULT 'reserved'::text NOT NULL,
    actual_credits numeric(20,9),
    actual_seconds bigint,
    provider_request_id text,
    inserted_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    finished_at timestamp with time zone,
    CONSTRAINT usage_reservations_check CHECK (((actual_credits >= (0)::numeric) AND (actual_credits <= credits))),
    CONSTRAINT usage_reservations_check1 CHECK (((actual_seconds >= 0) AND (actual_seconds <= sandbox_seconds))),
    CONSTRAINT usage_reservations_credits_check CHECK (((credits > (0)::numeric) AND (credits <> 'NaN'::numeric))),
    CONSTRAINT usage_reservations_sandbox_seconds_check CHECK ((sandbox_seconds >= 0)),
    CONSTRAINT usage_reservations_state_check CHECK ((state = ANY (ARRAY['reserved'::text, 'settled'::text, 'released'::text])))
);
-- next
CREATE TABLE public.usage_resources (
    tenant_id uuid NOT NULL,
    kind text NOT NULL,
    key text NOT NULL,
    amount bigint NOT NULL,
    CONSTRAINT usage_resources_amount_check CHECK ((amount >= 0)),
    CONSTRAINT usage_resources_key_check CHECK (((length(key) >= 1) AND (length(key) <= 200))),
    CONSTRAINT usage_resources_kind_check CHECK ((kind = ANY (ARRAY['project'::text, 'current_bytes'::text, 'retained_bytes'::text])))
);
-- next
CREATE TABLE public.usage_sessions (
    id uuid NOT NULL,
    tenant_id uuid NOT NULL,
    active boolean DEFAULT true NOT NULL,
    inserted_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL
);
-- next
CREATE TABLE public.worker_commands (
    session_id uuid NOT NULL,
    seq bigint NOT NULL,
    kind text NOT NULL,
    payload jsonb NOT NULL,
    inserted_at timestamp without time zone NOT NULL,
    CONSTRAINT worker_commands_kind CHECK ((kind = ANY (ARRAY['restore'::text, 'turn'::text, 'stage'::text, 'checkpoint'::text, 'stop'::text, 'fit_photo'::text])))
);
-- next
CREATE TABLE public.worker_event_consumers (
    consumer text NOT NULL,
    started_at timestamp without time zone DEFAULT now() NOT NULL
);
-- next
CREATE TABLE public.worker_event_cursors (
    session_id uuid NOT NULL,
    consumer text NOT NULL,
    seq bigint DEFAULT 0 NOT NULL,
    text_bytes bigint DEFAULT 0 NOT NULL,
    tool_entries bigint DEFAULT 0 NOT NULL
);
-- next
CREATE TABLE public.worker_events (
    session_id uuid NOT NULL,
    seq bigint NOT NULL,
    kind text NOT NULL,
    payload jsonb NOT NULL,
    inserted_at timestamp without time zone NOT NULL,
    CONSTRAINT worker_events_kind CHECK ((kind = ANY (ARRAY['progress'::text, 'chat'::text, 'artifact'::text, 'fit_claim'::text, 'checkpoint'::text, 'turn_completed'::text, 'stopped'::text, 'command_ack'::text, 'fit_claim_refused'::text])))
);
-- next
ALTER TABLE ONLY public.billing_founders ALTER COLUMN id SET DEFAULT nextval('public.billing_founders_id_seq'::regclass);
-- next
ALTER TABLE ONLY public.checkpoints ALTER COLUMN id SET DEFAULT nextval('public.checkpoints_id_seq'::regclass);
-- next
ALTER TABLE ONLY public.ledger_entries ALTER COLUMN id SET DEFAULT nextval('public.ledger_entries_id_seq'::regclass);
-- next
ALTER TABLE ONLY public.reservations ALTER COLUMN id SET DEFAULT nextval('public.reservations_id_seq'::regclass);
-- next
ALTER TABLE ONLY public.screen_decisions ALTER COLUMN id SET DEFAULT nextval('public.screen_decisions_id_seq'::regclass);
-- next
ALTER TABLE ONLY public.screening_audit_events ALTER COLUMN id SET DEFAULT nextval('public.screening_audit_events_id_seq'::regclass);
-- next
ALTER TABLE ONLY public.usage_grants ALTER COLUMN id SET DEFAULT nextval('public.usage_grants_id_seq'::regclass);
-- next
ALTER TABLE ONLY public.billing_checkouts
    ADD CONSTRAINT billing_checkouts_pkey PRIMARY KEY (id);
-- next
ALTER TABLE ONLY public.billing_customers
    ADD CONSTRAINT billing_customers_pkey PRIMARY KEY (tenant_id);
-- next
ALTER TABLE ONLY public.billing_events
    ADD CONSTRAINT billing_events_pkey PRIMARY KEY (id);
-- next
ALTER TABLE ONLY public.billing_founders
    ADD CONSTRAINT billing_founders_pkey PRIMARY KEY (id);
-- next
ALTER TABLE ONLY public.billing_invoices
    ADD CONSTRAINT billing_invoices_pkey PRIMARY KEY (id);
-- next
ALTER TABLE ONLY public.billing_trial_markers
    ADD CONSTRAINT billing_trial_markers_pkey PRIMARY KEY (key);
-- next
ALTER TABLE ONLY public.billing_trials
    ADD CONSTRAINT billing_trials_pkey PRIMARY KEY (id);
-- next
ALTER TABLE ONLY public.byo_credentials
    ADD CONSTRAINT byo_credentials_pkey PRIMARY KEY (tenant_id);
-- next
ALTER TABLE ONLY public.checkpoints
    ADD CONSTRAINT checkpoints_pkey PRIMARY KEY (id);
-- next
ALTER TABLE ONLY public.fit_claims
    ADD CONSTRAINT fit_claims_pkey PRIMARY KEY (id);
-- next
ALTER TABLE ONLY public.ledger_entries
    ADD CONSTRAINT ledger_entries_pkey PRIMARY KEY (id);
-- next
ALTER TABLE ONLY public.private_chat_entries
    ADD CONSTRAINT private_chat_entries_pkey PRIMARY KEY (id);
-- next
ALTER TABLE ONLY public.project_mirrors
    ADD CONSTRAINT project_mirrors_pkey PRIMARY KEY (project_id);
-- next
ALTER TABLE ONLY public.reservations
    ADD CONSTRAINT reservations_pkey PRIMARY KEY (id);
-- next
ALTER TABLE ONLY public.sandbox_attempts
    ADD CONSTRAINT sandbox_attempts_pkey PRIMARY KEY (id);
-- next
ALTER TABLE ONLY public.sandbox_terminals
    ADD CONSTRAINT sandbox_terminals_pkey PRIMARY KEY (attempt_id);
-- next
ALTER TABLE ONLY public.screen_decisions
    ADD CONSTRAINT screen_decisions_pkey PRIMARY KEY (id);
-- next
ALTER TABLE ONLY public.screening_audit_events
    ADD CONSTRAINT screening_audit_events_pkey PRIMARY KEY (id);
-- next
ALTER TABLE ONLY public.screening_policies
    ADD CONSTRAINT screening_policies_pkey PRIMARY KEY (id);
-- next
ALTER TABLE ONLY public.sessions
    ADD CONSTRAINT sessions_pkey PRIMARY KEY (id);
-- next
ALTER TABLE ONLY public.subscriptions
    ADD CONSTRAINT subscriptions_pkey PRIMARY KEY (id);
-- next
ALTER TABLE ONLY public.usage_accounts
    ADD CONSTRAINT usage_accounts_pkey PRIMARY KEY (tenant_id);
-- next
ALTER TABLE ONLY public.usage_allocations
    ADD CONSTRAINT usage_allocations_pkey PRIMARY KEY (reservation_id, grant_id);
-- next
ALTER TABLE ONLY public.usage_breaker_days
    ADD CONSTRAINT usage_breaker_days_pkey PRIMARY KEY (day);
-- next
ALTER TABLE ONLY public.usage_grants
    ADD CONSTRAINT usage_grants_pkey PRIMARY KEY (id);
-- next
ALTER TABLE ONLY public.usage_grants
    ADD CONSTRAINT usage_grants_tenant_id_reference_key UNIQUE (tenant_id, reference);
-- next
ALTER TABLE ONLY public.usage_reservations
    ADD CONSTRAINT usage_reservations_pkey PRIMARY KEY (id);
-- next
ALTER TABLE ONLY public.usage_reservations
    ADD CONSTRAINT usage_reservations_provider_request_id_key UNIQUE (provider_request_id);
-- next
ALTER TABLE ONLY public.usage_resources
    ADD CONSTRAINT usage_resources_pkey PRIMARY KEY (tenant_id, kind, key);
-- next
ALTER TABLE ONLY public.usage_sessions
    ADD CONSTRAINT usage_sessions_pkey PRIMARY KEY (id);
-- next
ALTER TABLE ONLY public.worker_commands
    ADD CONSTRAINT worker_commands_pkey PRIMARY KEY (session_id, seq);
-- next
ALTER TABLE ONLY public.worker_event_consumers
    ADD CONSTRAINT worker_event_consumers_pkey PRIMARY KEY (consumer);
-- next
ALTER TABLE ONLY public.worker_event_cursors
    ADD CONSTRAINT worker_event_cursors_pkey PRIMARY KEY (session_id, consumer);
-- next
ALTER TABLE ONLY public.worker_events
    ADD CONSTRAINT worker_events_pkey PRIMARY KEY (session_id, seq);
-- next
CREATE UNIQUE INDEX billing_checkouts_stripe_id_index ON public.billing_checkouts USING btree (stripe_id);
-- next
CREATE UNIQUE INDEX billing_customers_stripe_id_index ON public.billing_customers USING btree (stripe_id);
-- next
CREATE INDEX billing_founders_offer_key_index ON public.billing_founders USING btree (offer_key);
-- next
CREATE UNIQUE INDEX billing_founders_tenant_id_offer_key_index ON public.billing_founders USING btree (tenant_id, offer_key);
-- next
CREATE INDEX billing_invoices_subscription_id_index ON public.billing_invoices USING btree (subscription_id);
-- next
CREATE INDEX billing_trial_markers_trial_id_index ON public.billing_trial_markers USING btree (trial_id);
-- next
CREATE INDEX billing_trials_device_hash_index ON public.billing_trials USING btree (device_hash);
-- next
CREATE INDEX billing_trials_state_starts_at_index ON public.billing_trials USING btree (state, starts_at);
-- next
CREATE UNIQUE INDEX billing_trials_tenant_id_index ON public.billing_trials USING btree (tenant_id);
-- next
CREATE INDEX chat_events_staged_upload_key ON public.chat_events USING btree (project_id, (((entry -> 'staged_upload'::text) ->> 'key'::text))) WHERE (((entry -> 'staged_upload'::text) ->> 'key'::text) IS NOT NULL);
-- next
CREATE INDEX checkpoints_project_id_sha256_index ON public.checkpoints USING btree (project_id, sha256);
-- next
CREATE UNIQUE INDEX checkpoints_project_id_version_index ON public.checkpoints USING btree (project_id, version);
-- next
CREATE UNIQUE INDEX fit_claims_project_id_part_id_index ON public.fit_claims USING btree (project_id, part_id);
-- next
CREATE INDEX fit_claims_tenant_id_inserted_at_index ON public.fit_claims USING btree (tenant_id, inserted_at);
-- next
CREATE UNIQUE INDEX fit_claims_tenant_id_photo_sha256_index ON public.fit_claims USING btree (tenant_id, photo_sha256);
-- next
CREATE UNIQUE INDEX ledger_entries_reservation_kind ON public.ledger_entries USING btree (reservation_id, kind);
-- next
CREATE INDEX private_chat_entries_project_slug_id_index ON public.private_chat_entries USING btree (project_slug, id);
-- next
CREATE INDEX project_mirrors_opened_at_index ON public.project_mirrors USING btree (opened_at);
-- next
CREATE UNIQUE INDEX reservations_email_index ON public.reservations USING btree (email);
-- next
CREATE UNIQUE INDEX sandbox_attempts_bootstrap_hash_index ON public.sandbox_attempts USING btree (bootstrap_hash);
-- next
CREATE UNIQUE INDEX sandbox_attempts_session_id_index ON public.sandbox_attempts USING btree (session_id);
-- next
CREATE INDEX sandbox_attempts_terminal_at_lease_expires_at_index ON public.sandbox_attempts USING btree (terminal_at, lease_expires_at);
-- next
CREATE INDEX sandbox_attempts_user_id_inserted_at_index ON public.sandbox_attempts USING btree (user_id, inserted_at) WHERE speculative;
-- next
CREATE UNIQUE INDEX sandbox_one_inflight ON public.sandbox_attempts USING btree (user_id) WHERE (terminal_at IS NULL);
-- next
CREATE INDEX screen_decisions_inserted_at_index ON public.screen_decisions USING btree (inserted_at) WHERE (review_required AND (reviewed_at IS NULL));
-- next
CREATE INDEX screen_decisions_project_slug_message_id_index ON public.screen_decisions USING btree (project_slug, message_id);
-- next
CREATE UNIQUE INDEX screen_decisions_request_id_index ON public.screen_decisions USING btree (request_id);
-- next
CREATE INDEX screening_audit_events_decision_id_index ON public.screening_audit_events USING btree (decision_id);
-- next
CREATE UNIQUE INDEX sessions_attempt_token_index ON public.sessions USING btree (attempt_token);
-- next
CREATE UNIQUE INDEX sessions_bootstrap_token_hash_index ON public.sessions USING btree (bootstrap_token_hash);
-- next
CREATE INDEX sessions_lease_expires_at_index ON public.sessions USING btree (lease_expires_at);
-- next
CREATE INDEX sessions_state_lease_expires_at_index ON public.sessions USING btree (state, lease_expires_at);
-- next
CREATE UNIQUE INDEX sessions_task_arn_index ON public.sessions USING btree (task_arn);
-- next
CREATE INDEX subscriptions_tenant_id_index ON public.subscriptions USING btree (tenant_id);
-- next
CREATE INDEX usage_reservations_tenant_session ON public.usage_reservations USING btree (tenant_id, session_id);
-- next
CREATE INDEX worker_commands_fit_photo_key ON public.worker_commands USING btree (((payload ->> 'key'::text))) WHERE (kind = 'fit_photo'::text);
-- next
CREATE INDEX worker_events_fit_claim_key ON public.worker_events USING btree (session_id, ((payload ->> 'key'::text))) WHERE (kind = 'fit_claim'::text);
-- next
CREATE INDEX worker_events_fit_claim_refused_key ON public.worker_events USING btree (session_id, ((payload ->> 'key'::text))) WHERE (kind = 'fit_claim_refused'::text);
-- next
CREATE TRIGGER sessions_clear_sealed_credential BEFORE INSERT OR UPDATE ON public.sessions FOR EACH ROW WHEN ((((new.state)::text <> 'active'::text) AND (new.sealed_credential IS NOT NULL))) EXECUTE FUNCTION public.clear_sealed_credential();
-- next
CREATE TRIGGER worker_command_inserted AFTER INSERT ON public.worker_commands FOR EACH ROW EXECUTE FUNCTION public.notify_worker_command();
-- next
ALTER TABLE ONLY public.billing_checkouts
    ADD CONSTRAINT billing_checkouts_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES public.billing_customers(tenant_id);
-- next
ALTER TABLE ONLY public.billing_customers
    ADD CONSTRAINT billing_customers_current_subscription_id_fkey FOREIGN KEY (current_subscription_id) REFERENCES public.subscriptions(id) ON DELETE SET NULL;
-- next
ALTER TABLE ONLY public.billing_customers
    ADD CONSTRAINT billing_customers_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES public.tenants(id);
-- next
ALTER TABLE ONLY public.billing_founders
    ADD CONSTRAINT billing_founders_checkout_id_fkey FOREIGN KEY (checkout_id) REFERENCES public.billing_checkouts(id);
-- next
ALTER TABLE ONLY public.billing_founders
    ADD CONSTRAINT billing_founders_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES public.tenants(id);
-- next
ALTER TABLE ONLY public.billing_invoices
    ADD CONSTRAINT billing_invoices_subscription_id_fkey FOREIGN KEY (subscription_id) REFERENCES public.subscriptions(id);
-- next
ALTER TABLE ONLY public.billing_invoices
    ADD CONSTRAINT billing_invoices_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES public.billing_customers(tenant_id);
-- next
ALTER TABLE ONLY public.billing_trial_markers
    ADD CONSTRAINT billing_trial_markers_trial_id_fkey FOREIGN KEY (trial_id) REFERENCES public.billing_trials(id) ON DELETE SET NULL;
-- next
ALTER TABLE ONLY public.billing_trials
    ADD CONSTRAINT billing_trials_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES public.tenants(id);
-- next
ALTER TABLE ONLY public.byo_credentials
    ADD CONSTRAINT byo_credentials_connected_by_fkey FOREIGN KEY (connected_by) REFERENCES public.users(id) ON DELETE SET NULL;
-- next
ALTER TABLE ONLY public.byo_credentials
    ADD CONSTRAINT byo_credentials_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES public.tenants(id) ON DELETE CASCADE;
-- next
ALTER TABLE ONLY public.checkpoints
    ADD CONSTRAINT checkpoints_project_id_fkey FOREIGN KEY (project_id) REFERENCES public.projects(id) ON DELETE RESTRICT;
-- next
ALTER TABLE ONLY public.fit_claims
    ADD CONSTRAINT fit_claims_project_id_fkey FOREIGN KEY (project_id) REFERENCES public.projects(id) ON DELETE SET NULL;
-- next
ALTER TABLE ONLY public.fit_claims
    ADD CONSTRAINT fit_claims_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES public.tenants(id) ON DELETE RESTRICT;
-- next
ALTER TABLE ONLY public.ledger_entries
    ADD CONSTRAINT ledger_entries_grant_id_fkey FOREIGN KEY (grant_id) REFERENCES public.usage_grants(id);
-- next
ALTER TABLE ONLY public.ledger_entries
    ADD CONSTRAINT ledger_entries_reservation_id_fkey FOREIGN KEY (reservation_id) REFERENCES public.usage_reservations(id);
-- next
ALTER TABLE ONLY public.ledger_entries
    ADD CONSTRAINT ledger_entries_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES public.usage_accounts(tenant_id);
-- next
ALTER TABLE ONLY public.project_mirrors
    ADD CONSTRAINT project_mirrors_project_id_fkey FOREIGN KEY (project_id) REFERENCES public.projects(id) ON DELETE CASCADE;
-- next
ALTER TABLE ONLY public.sandbox_attempts
    ADD CONSTRAINT sandbox_attempts_project_id_fkey FOREIGN KEY (project_id) REFERENCES public.projects(id);
-- next
ALTER TABLE ONLY public.sandbox_attempts
    ADD CONSTRAINT sandbox_attempts_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES public.tenants(id);
-- next
ALTER TABLE ONLY public.sandbox_attempts
    ADD CONSTRAINT sandbox_attempts_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(id);
-- next
ALTER TABLE ONLY public.sandbox_terminals
    ADD CONSTRAINT sandbox_terminals_attempt_id_fkey FOREIGN KEY (attempt_id) REFERENCES public.sandbox_attempts(id);
-- next
ALTER TABLE ONLY public.screen_decisions
    ADD CONSTRAINT screen_decisions_session_id_fkey FOREIGN KEY (session_id) REFERENCES public.sessions(id) ON DELETE SET NULL;
-- next
ALTER TABLE ONLY public.subscriptions
    ADD CONSTRAINT subscriptions_checkout_id_fkey FOREIGN KEY (checkout_id) REFERENCES public.billing_checkouts(id);
-- next
ALTER TABLE ONLY public.subscriptions
    ADD CONSTRAINT subscriptions_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES public.billing_customers(tenant_id);
-- next
ALTER TABLE ONLY public.usage_accounts
    ADD CONSTRAINT usage_accounts_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES public.tenants(id);
-- next
ALTER TABLE ONLY public.usage_allocations
    ADD CONSTRAINT usage_allocations_grant_id_fkey FOREIGN KEY (grant_id) REFERENCES public.usage_grants(id);
-- next
ALTER TABLE ONLY public.usage_allocations
    ADD CONSTRAINT usage_allocations_reservation_id_fkey FOREIGN KEY (reservation_id) REFERENCES public.usage_reservations(id);
-- next
ALTER TABLE ONLY public.usage_grants
    ADD CONSTRAINT usage_grants_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES public.usage_accounts(tenant_id);
-- next
ALTER TABLE ONLY public.usage_reservations
    ADD CONSTRAINT usage_reservations_session_id_fkey FOREIGN KEY (session_id) REFERENCES public.usage_sessions(id);
-- next
ALTER TABLE ONLY public.usage_reservations
    ADD CONSTRAINT usage_reservations_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES public.usage_accounts(tenant_id);
-- next
ALTER TABLE ONLY public.usage_resources
    ADD CONSTRAINT usage_resources_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES public.usage_accounts(tenant_id);
-- next
ALTER TABLE ONLY public.usage_sessions
    ADD CONSTRAINT usage_sessions_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES public.usage_accounts(tenant_id);
-- next
ALTER TABLE ONLY public.worker_commands
    ADD CONSTRAINT worker_commands_session_id_fkey FOREIGN KEY (session_id) REFERENCES public.sessions(id) ON DELETE CASCADE;
-- next
ALTER TABLE ONLY public.worker_event_cursors
    ADD CONSTRAINT worker_event_cursors_session_id_fkey FOREIGN KEY (session_id) REFERENCES public.sessions(id) ON DELETE CASCADE;
-- next
ALTER TABLE ONLY public.worker_events
    ADD CONSTRAINT worker_events_session_id_fkey FOREIGN KEY (session_id) REFERENCES public.sessions(id) ON DELETE CASCADE;
