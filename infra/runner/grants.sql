GRANT USAGE ON SCHEMA public TO clay_gateway;
GRANT SELECT ON public.worker_commands TO clay_gateway;
GRANT EXECUTE ON FUNCTION public.session_state(uuid) TO clay_gateway;
GRANT EXECUTE ON FUNCTION public.consume_bootstrap(bytea, text) TO clay_gateway;
GRANT EXECUTE ON FUNCTION public.append_worker_event(uuid, bigint, text, text) TO clay_gateway;
