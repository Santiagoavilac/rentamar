-- Traída de la base en vivo (supabase_migrations.schema_migrations, versión 20260914150737): se aplicó directo y faltaba en el repo.

-- La vista es un detalle interno de list_access_entries / get_access_entry_by_qr_token: no
-- debe quedar expuesta como endpoint propio de PostgREST (saltaría el chequeo de rol que
-- hacen esas dos funciones).
revoke all on public.access_entries_view from public, anon, authenticated;
;
