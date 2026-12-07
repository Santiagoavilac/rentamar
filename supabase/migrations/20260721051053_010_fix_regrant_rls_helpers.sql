-- Traída de la base en vivo (supabase_migrations.schema_migrations, versión 20260721051053): se aplicó directo y faltaba en el repo.
-- Corrección: is_admin/is_staff deben permanecer ejecutables (los invocan las
-- políticas RLS en el contexto del rol que consulta). Se restauran los grants.
grant execute on function public.is_admin() to anon, authenticated;
grant execute on function public.is_staff() to anon, authenticated;;
