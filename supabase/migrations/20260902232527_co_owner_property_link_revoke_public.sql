-- Traída de la base en vivo (supabase_migrations.schema_migrations, versión 20260902232527): se aplicó directo y faltaba en el repo.
-- El revoke a anon no alcanzaba: el grant por defecto es a PUBLIC. La política de bookings
-- se evalúa con el rol que consulta, así que authenticated tiene que conservar el execute.
revoke execute on function public.is_co_owner_of(uuid) from public;
grant execute on function public.is_co_owner_of(uuid) to authenticated, service_role;;
