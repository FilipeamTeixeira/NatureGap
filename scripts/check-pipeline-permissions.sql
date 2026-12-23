-- Read-only checks for supabase/migrations/20261222090000_restrict_pipeline_import.sql.
--
--   psql "$DATABASE_URL" -f scripts/check-pipeline-permissions.sql
--   (or paste into the Supabase SQL editor)
--
-- Every row should read result = 'ok'. Nothing here writes.
--
-- Do not test an app user here with "set role authenticated": the session still
-- belongs to postgres, so can_manage_pipeline_datasets() stays true. Call it
-- through the API as that user instead; it should return false.

with import_functions(fn) as (
  values
    ('public.can_manage_pipeline_datasets()'),
    ('public.promote_pipeline_dataset(text,text)'),
    ('public.purge_pipeline_dataset_snapshot(text,text)'),
    ('public.import_pipeline_dataset(text,text,timestamptz,text,text,text,jsonb,jsonb,boolean)'),
    ('public.import_pipeline_dataset_prepare(text,text,timestamptz,text,text,text)'),
    ('public.import_pipeline_dataset_cells_batch(text,text,timestamptz,jsonb)'),
    ('public.import_pipeline_dataset_finalize(text,text,timestamptz,integer,jsonb,boolean)')
),
app_views(view_name) as (
  values
    ('public.pipeline_observations_export'),
    ('public.analysis_quick_sightings'),
    ('public.analysis_structured_surveys'),
    ('public.analysis_survey_records')
)
-- 1. Visitors without an account cannot run any import function.
select 'visitors cannot run import functions' as check_name,
  case when bool_or(has_function_privilege('anon', fn, 'execute')) then 'FAIL' else 'ok' end as result
from import_functions

union all
-- 2. The permission check looks at who logged in, not at the function owner.
select 'permission check uses the login role',
  case when prosrc ilike '%session_user%' and prosrc not ilike '%current_user%' then 'ok' else 'FAIL' end
from pg_proc
where oid = 'public.can_manage_pipeline_datasets()'::regprocedure

union all
-- 3. Every import function that can be called still asks for permission.
select 'every import function asks for permission',
  case when bool_and(p.prosrc ilike '%can_manage_pipeline_datasets()%') then 'ok' else 'FAIL' end
from import_functions f
join pg_proc p on p.oid = f.fn::regprocedure
where f.fn <> 'public.can_manage_pipeline_datasets()'

union all
-- 4. This connection (the pipeline's own) can still import.
select 'pipeline connection can still import',
  case when public.can_manage_pipeline_datasets() then 'ok' else 'FAIL' end

union all
-- 5. App users cannot read or write through the analysis and export views.
select 'app users have no access to analysis views',
  case when bool_or(has_table_privilege(r.role_name, v.view_name, 'select,insert,update,delete')) then 'FAIL' else 'ok' end
from app_views v
cross join (values ('anon'), ('authenticated')) as r(role_name);
