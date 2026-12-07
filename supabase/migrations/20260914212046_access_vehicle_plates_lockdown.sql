-- Traída de la base en vivo (supabase_migrations.schema_migrations, versión 20260914212046): se aplicó directo y faltaba en el repo.
revoke all on function public.set_access_vehicle_plate(uuid, uuid, text) from public, anon;;
