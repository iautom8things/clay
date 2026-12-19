CREATE OR REPLACE FUNCTION public.usage_grant(p_tenant uuid, p_kind text, p_credits numeric,
  p_reference text, p_start timestamptz, p_end timestamptz)
RETURNS jsonb LANGUAGE plpgsql SET search_path = pg_catalog, public, pg_temp AS $$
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
CREATE OR REPLACE FUNCTION public.usage_resource(p_tenant uuid, p_kind text, p_key text, p_amount bigint)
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
  IF p_amount > COALESCE(v_old, 0) AND
     v_total - COALESCE(v_old, 0) + p_amount > (CASE WHEN p_kind = 'project' THEN a.project_limit ELSE a.storage_limit_bytes END) THEN
    RETURN jsonb_build_object('error', CASE WHEN p_kind = 'project' THEN 'project_cap' ELSE 'storage_cap' END);
  END IF;
  INSERT INTO public.usage_resources VALUES (p_tenant, p_kind, p_key, p_amount)
    ON CONFLICT (tenant_id, kind, key) DO UPDATE SET amount = excluded.amount;
  RETURN jsonb_build_object('amount', p_amount);
END $$;
