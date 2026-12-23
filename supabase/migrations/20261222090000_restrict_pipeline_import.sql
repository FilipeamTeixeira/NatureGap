-- Restrict pipeline import, promote and purge to app admins and the direct
-- postgres connection.
--
-- can_manage_pipeline_datasets() is SECURITY DEFINER, so current_user inside it
-- is always the function owner (postgres) and the check passed for every
-- caller, anonymous visitors included. session_user is the role that logged in:
-- 'postgres' for DATABASE_URL and the SQL editor, 'authenticator' for every
-- request through the API.

set search_path = public, auth;

create or replace function public.can_manage_pipeline_datasets()
returns boolean
language sql
stable
security definer
set search_path = public, auth
as $$
  select public.is_admin()
    or session_user in ('postgres', 'supabase_admin')
$$;

-- ── Functions: signed-in callers only, and only admins pass the check ────────
-- Postgres lets everyone (PUBLIC) execute a new function unless it is revoked.
-- The existing grants to authenticated stay, so an app admin keeps access.

revoke execute on function public.can_manage_pipeline_datasets() from public, anon;
revoke execute on function public.promote_pipeline_dataset(text, text) from public, anon;
revoke execute on function public.purge_pipeline_dataset_snapshot(text, text) from public, anon;
revoke execute on function public.import_pipeline_dataset(text, text, timestamptz, text, text, text, jsonb, jsonb, boolean) from public, anon;
revoke execute on function public.import_pipeline_dataset_prepare(text, text, timestamptz, text, text, text) from public, anon;
revoke execute on function public.import_pipeline_dataset_cells_batch(text, text, timestamptz, jsonb) from public, anon;
revoke execute on function public.import_pipeline_dataset_finalize(text, text, timestamptz, integer, jsonb, boolean) from public, anon;

-- ── Views: no app access at all ──────────────────────────────────────────────
-- 20261002090000 revoked select only. Two of these views are simple enough for
-- Postgres to accept writes through them, with the view owner's rights, which
-- skips row-level security on the base tables.

revoke all on public.analysis_quick_sightings from public, anon, authenticated;
revoke all on public.analysis_structured_surveys from public, anon, authenticated;
revoke all on public.analysis_survey_records from public, anon, authenticated;
revoke all on public.pipeline_observations_export from public, anon, authenticated;
