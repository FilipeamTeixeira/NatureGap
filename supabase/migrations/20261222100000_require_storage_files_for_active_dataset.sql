-- Refuse to activate a dataset whose files are not in Storage.
--
-- The site follows the active row in pipeline_datasets, so activating a dataset
-- before its upload takes the city offline. import_to_postgres.R compares every
-- file before it publishes; this is the backstop for the other routes
-- (promote_pipeline_dataset, the import functions, plain SQL). It only asks for
-- the manifest and at least one map tile archive.
--
-- Checked when a row becomes active. A row that is already active can still be
-- updated, and deactivating is never blocked.

create or replace function public.require_storage_files_for_active_dataset()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  -- Rows store "pipeline-export/<city>/<dataset>/…"; Storage names objects
  -- without the bucket.
  manifest_name text := regexp_replace(new.manifest_path, '^pipeline-export/', '');
  folder text := rtrim(regexp_replace(new.storage_prefix, '^pipeline-export/', ''), '/') || '/';
  has_manifest boolean;
  has_tiles boolean;
begin
  if tg_op = 'UPDATE' and old.is_active then
    return new;
  end if;

  -- Replaced or deleted versions of a file do not count. Read through jsonb
  -- because older Storage releases do not have these two columns.
  select
    coalesce(bool_or(o.name = manifest_name), false),
    coalesce(bool_or(right(o.name, 8) = '.pmtiles'), false)
  into has_manifest, has_tiles
  from storage.objects o
  where o.bucket_id = 'pipeline-export'
    and (o.name = manifest_name or starts_with(o.name, folder))
    and to_jsonb(o)->>'archived_at' is null
    and coalesce(to_jsonb(o)->>'is_delete_marker', 'false') = 'false';

  if not (has_manifest and has_tiles) then
    raise exception 'Dataset %/% cannot go live: % not in Storage.',
      new.city_id, new.dataset_id,
      case
        when has_manifest then 'its map tiles (.pmtiles) are'
        when has_tiles then 'its manifest.json is'
        else 'its manifest.json and map tiles (.pmtiles) are'
      end
      using errcode = 'check_violation',
        hint = 'Upload the dataset folder to the pipeline-export bucket, then publish it (docs/pipeline-runbook.md, "Publish a dataset").';
  end if;

  return new;
end;
$$;

drop trigger if exists pipeline_datasets_require_storage_files on public.pipeline_datasets;
create trigger pipeline_datasets_require_storage_files
before insert or update on public.pipeline_datasets
for each row
when (new.is_active)
execute function public.require_storage_files_for_active_dataset();
