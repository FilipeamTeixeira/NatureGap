# Pipeline Runbook

## Restore Map Tiles From Existing Exports

Use this when `pipeline/data/<city>/export/hexgrid.pmtiles` already exists and
you only need the Storage bucket in the current manifest-based structure.

```bash
npm run stage:pipeline-export -- --city yokohama --version 20260627T120000Z
```

This creates:

```text
pipeline-export/
  yokohama/
    current.json
    20260627T120000Z/
      manifest.json
      hexgrid.pmtiles
      parks.geojson.gz
      park-stats.json
      cell_attributes.geojson.gz
      cell-details.manifest.json
      cell-details/cell-details-000.json.gz ...
      top_interventions.json
```

GeoJSON products and cell-detail shards are gzipped — see
[Compression](data-contract.md#compression). Upload them as-is; do **not**
decompress before upload and do not set a `Content-Encoding` header.
`manifest.json` and `current.json` stay uncompressed because they are the
bootstrap that tells a reader which files exist.

Upload the contents into the Supabase Storage bucket named `pipeline-export`.
Inside the bucket, object paths should start with the city id:

```text
yokohama/current.json
yokohama/20260627T120000Z/manifest.json
yokohama/20260627T120000Z/hexgrid.pmtiles
```

Do not include another leading `pipeline-export/` folder inside the bucket.

## Preview an export locally before publishing

Export with the database import off, so nothing leaves the machine:

```bash
cd pipeline && NATUREGAP_CITY=porto POSTGRES_IMPORT_ENABLED=0 POSTGRES_IMPORT_REQUIRED=0 Rscript --vanilla 06_export/export.R
```

The export still rewrites `pipeline-export/<city>/current.json` on disk; copy
the previous one back if it should keep matching what is published. Then:

```bash
npm run dev:local-export
```

`next dev` with `NEXT_PUBLIC_PIPELINE_LOCAL_EXPORT=1`: every pipeline file —
pointers, manifests, tiles, cell details, park stats — is read from
`pipeline-export/` through `/api/local-pipeline` instead of Storage, and each
city opens on its **newest local dataset folder**, whatever `current.json`
says. Cities with no local folder simply do not appear. Accounts, wards, events
and layer statistics still come from Supabase. A production build ignores the
variable and the route answers 404 (`src/lib/local-pipeline.ts`).

## Manual publish workflow (safe)

There are **two separate stores**:

| Store | What you upload | What reads it |
| --- | --- | --- |
| **Storage** bucket `pipeline-export` | PMTiles, GeoJSON, `current.json` | Map tiles, park stats |
| **PostgreSQL** | Nothing manual — loaded by import | Cell detail panel, `pipeline_datasets` registry |

Uploading to Storage alone is safe and correct for map rendering, but
`pipeline_datasets` and `cell_attributes` stay stale until import runs.

### Step 1 — Upload to Storage (manual, safe)

Upload the whole versioned folder, then the city pointer:

```text
<city-id>/<dataset-id>/…                             (every file the export staged)
<city-id>/<dataset-id>/hexgrid.pmtiles               (or hexgrid-shard-NN.pmtiles when SHARD_TILES is on)
<city-id>/<dataset-id>/cell-details/cell-details-NNN.json.gz
<city-id>/current.json                               (last: the site falls back to it)
```

The `current.json` to upload is the one the export wrote. If it was restored to
the published copy after a local check, write it back from the dataset folder
(`datasetId`, `manifest`, `hexgridShards`). The bucket is public-read, so every
file is public: `top_interventions.json` carries no observer ids or dates since
2026-10-06 (06_export/export.R drops them). No database credentials are
involved.

### Step 2 — Apply pending migrations

If import fails with missing columns (e.g. `ecological_residual_normalized`),
the remote database is behind the repo. Apply migrations first:

```bash
supabase db push --linked
```

Or apply the schema backfill helper (use `Rscript`, not `source()`):

```bash
npm run apply:pipeline-migrations
```

Sourcing the script in RStudio can trigger an RPostgres `bad_weak_ptr` error.

### Step 3 — Import into PostgreSQL (trusted operator only)

Run locally with `DATABASE_URL` in `.env.local` (never commit this file):

```bash
npm run sync:pipeline-from-storage
```

This downloads each city's active Storage dataset and calls
`import_pipeline_dataset()` over a direct Postgres connection. Only
**pipeline import/promote** functions accept the postgres role; app admin
checks (`is_admin()`) are unchanged.

Verify:

```sql
select city_id, dataset_id, is_active, generated_at
from public.pipeline_datasets
order by generated_at desc;
```

`dataset_id` and `generated_at` should match the `current.json` you uploaded.

### Publish a dataset

The site follows the active row in `pipeline_datasets`. Exporting does not
change it: a dataset goes live only when this command is run, one city at a
time, after its files are uploaded (Step 1):

```bash
cd pipeline && NATUREGAP_CITY=porto NATUREGAP_DATA_VERSION=<dataset-id> POSTGRES_IMPORT_REQUIRED=1 Rscript --vanilla 07_import/import_to_postgres.R
```

It reads the local export folder and first checks that the manifest and every
file it lists are in Storage at the right size
(`07_import/verify_storage_upload.R`, about 10 seconds). If anything is missing
it names the files, stops with an error and changes nothing. A `current.json`
that points to another dataset only gives a note.

Then check the live site. Earlier datasets stay in Storage until you delete
them, so there is a way back:

- **The site is wrong:** run the same command with the previous dataset id, and
  upload its `current.json` again. This needs that dataset's folder in
  `pipeline-export/<city>/` on this machine, so keep it until the new one is
  confirmed.
- **The site is right:** run the same command again with
  `PIPELINE_STORAGE_PRUNE=1` added. It deletes every other dataset of that city
  from Storage, which cannot be undone.

Until then Storage holds both versions (roughly 110–320 MB per city). If space
is tight, publish, check and prune one city before starting the next.

### Optional — promote without auto-activate

The database refuses to activate a dataset, by any route, unless its manifest
and at least one `.pmtiles` file are in Storage
(`20261222100000_require_storage_files_for_active_dataset.sql`). It does not
compare every file, so prefer the publish command above.

Import with `activate = false`, then promote manually as an app admin in the
SQL editor:

```sql
select public.promote_pipeline_dataset('yokohama', '20260721T111818Z');
```

Use this when you want a human checkpoint before the new version goes live.

## Sync Storage Uploads Into PostgreSQL

Uploading to the `pipeline-export` bucket updates map tiles and `current.json`
only. It does **not** update `public.pipeline_datasets`, `cell_attributes`, or
`green_spaces`. Those tables are populated by `07_import/import_to_postgres.R`
when `POSTGRES_IMPORT_ENABLED="1"` is set — not by the export step, and not when
Next.js reads `.env.local`.

After a manual bucket upload, sync the active Storage pointer into Postgres:

```bash
npm run sync:pipeline-from-storage
```

This downloads each city's `current.json` target from Storage into
`pipeline-export/<city>/`, then runs the existing R import for each city.
Requires `DATABASE_URL` and `NEXT_PUBLIC_SUPABASE_URL` in `.env.local`.

Dry-run (download only):

```bash
npm run sync:pipeline-from-storage -- --dry-run
```

Single city:

```bash
npm run sync:pipeline-from-storage -- --city yokohama
```

## Configure R/PostgreSQL

Copy `.env.example` to `.env.local` and set:

```text
DATABASE_URL="postgresql://..."
```

The R pipeline automatically reads:

```text
.env.local
.env
pipeline/.env.local
pipeline/.env
```

By default, the R pipeline does not connect to PostgreSQL. This keeps the
PMTiles/export path usable even when Supabase database access is unavailable.

Leave these unset or set to `"0"` for normal manual-upload runs:

```text
SUPABASE_OBSERVATIONS_ENABLED="0"
POSTGRES_IMPORT_ENABLED="0"
SUPABASE_OBSERVATIONS_REQUIRED="0"
POSTGRES_IMPORT_REQUIRED="0"
```

Enable database-backed steps only when you explicitly want them:

```text
SUPABASE_OBSERVATIONS_ENABLED="1"
POSTGRES_IMPORT_ENABLED="1"
```

Use strict flags only when you want the run to fail if Supabase observation
export or PostgreSQL import cannot happen:

```text
SUPABASE_OBSERVATIONS_REQUIRED="1"
POSTGRES_IMPORT_REQUIRED="1"
```

Leave all four flags as `"0"` when you are only regenerating local map products.
Note that the shipped `.env.example` sets `SUPABASE_OBSERVATIONS_ENABLED="1"`,
because a scheduled/production run must pull approved surveys — set it back to
`"0"` deliberately for a local dry-run.

One further optional flag lives in `.env.example` and is off by default:

```text
POSTGRES_IMPORT_CELL_ATTRIBUTES="0"
```

Set it to `"1"` only when you need full `cell_attributes` / `green_spaces` rows
in Postgres for PostGIS analysis. Heavy cell detail otherwise stays in Storage
and is read by the frontend from PMTiles and the `cell-details` shards.

## Stage Dependencies Worth Knowing

`START_STEP` (`Rscript run_pipeline.R N`) is a floor, not a selector: it runs step
N *and everything after it*, including step 4 connectivity, which the runner's own
header says runs on its own schedule. To re-run a single stage, source it directly:

```r
CITY <- "porto"
source("config.R")
source("05_patch/patch_aggregation.R")
```

`05_patch/patch_aggregation.R` needs `cell_taxa.json`, written by **step 3**
(`03_observations/observation_layer.R`), to pool distinct taxa per patch. It is
keyed by `cell_id`, so it must be regenerated whenever the grid is rebuilt.
`assert_cell_taxa_usable()` stops the run if the file is missing or if fewer than
half its keys match the current grid — both cases would otherwise produce a
different, wrong patch richness without saying so. To check by hand:

```bash
cd pipeline && Rscript -e 'suppressMessages({library(sf);library(jsonlite)}); t<-names(read_json(file.path("data",Sys.getenv("NATUREGAP_CITY","porto"),"processed/cell_taxa.json"),simplifyVector=FALSE)); g<-as.character(st_read(file.path("data",Sys.getenv("NATUREGAP_CITY","porto"),"processed/grid_residuals.gpkg"),quiet=TRUE,query="SELECT cell_id FROM grid_residuals")$cell_id); cat(sum(t %in% g),"of",length(t),"taxa keys match\n")'
```

Regenerating it is cheap when the tile caches (`tiled_combined.rds`,
`tiled_obs_all.rds`) are present — step 3 loads them instead of re-tiling. They
are rebuilt automatically when a raw observation file is newer than the cache
(the app-observation file counts only when its export is enabled). A change to
the code or to the gates in `config.R` is not detected: set
`FORCE_TILED_REPROCESS=1` for that.

`05_opportunity/opportunity_gap.R` (methodology §15) needs:

- `grid_residuals.gpkg` (step 5 residuals) and the **raw** observation files
  (`inat_observations.gpkg`, `gbif_observations.gpkg`): it rebuilds observations
  with `load_obs_for_tiling()` and its own 125 m GPS gate
  (`OPPORTUNITY_MAX_ACCURACY_M`), not from `tiled_obs_all.rds`, which is gated at
  30 m for the 20 m cell.
- the R package `FNN` (nearest neighbours for the greener-places comparison;
  in the README install list).
- the introduced-species caches written by `01_ingest/introduced_species.R`:
  `data/raw/griis/*.csv` (shared) and `data/<city>/raw/inat_introduced.csv`. The
  stage never fetches; run the ingest step once per city, or after deleting a
  cache to refresh it:

```bash
cd pipeline && NATUREGAP_CITY=porto Rscript --vanilla 01_ingest/introduced_species.R
```

When its outputs are present, `06_export/export.R` adds every cell outside the
render filter to the tiles as `opportunityOnly` (methodology §11, data contract
`hexgrid.pmtiles`). **Do not publish such an export until the deployed frontend
filters `opportunityOnly` cells out of every other layer** (the Room to grow
layer, `hexLayerFilter()` in `src/lib/layer-styles.ts`) — an older frontend
paints them in all layers. That is also why Porto, Amsterdam, Gent and Yokohama
now set `SHARD_TILES` (2, 3, 4 and 4 archives): the larger tileset is split to
stay under the 45 MB upload cap at zoom 18. If an export log shows `over the 45
MB upload cap — retiling at zoom 11-17`, raise that city's `SHARD_TILES_N`
rather than accept the lower zoom.

It never breaks a run: with an input missing or on any error it warns
(`Opportunity gap skipped for <city>: …`), writes nothing, and removes the
previous run's `opportunity_gap.csv` and `opportunity_model.json` so a stale gap
cannot be exported against a rebuilt grid. A city that fails its own validation
still gets both files, with `validation.pass = false` in the JSON. To run it
alone (about 4 min for Porto, 16 for Amsterdam and 30 for Gent, on four processes;
`OPPORTUNITY_CORES` sets how many, fewer needs less memory):

```bash
cd pipeline && NATUREGAP_CITY=porto Rscript --vanilla 05_opportunity/opportunity_gap.R
```

`04_connectivity/connectivity.R` also writes the patch stepping-stone scores
(`patch_connectivity.parquet`, methodology §9b; 1–3 min, up to 1.7 GB), with
its own cache check. `05_opportunity/green_focus.R` (methodology §16) builds the
Nature gap classes and needs the connectivity outputs, the patch scores,
`grid_residuals.gpkg`, the raw observation files and the introduced-species
caches; about 1 min per city, up to 2.2 GB. It never breaks a run and removes
its previous `green_focus.csv` / `green_focus.json` first. **Publish its export
before deploying a frontend whose default layer is the Nature gap** — a dataset
without `focusClass` leaves that layer empty.

```bash
cd pipeline && NATUREGAP_CITY=porto Rscript --vanilla -e 'source("config.R"); source("05_opportunity/green_focus.R")'
```

## Full Pipeline Refresh

Run this when you want to regenerate ecological outputs and import them into
PostgreSQL:

```bash
cd pipeline
Rscript run_pipeline.R
```

The full run:

1. Exports approved Supabase observations only when
   `SUPABASE_OBSERVATIONS_ENABLED="1"` or
   `SUPABASE_OBSERVATIONS_REQUIRED="1"`.
2. Runs the R ecological pipeline.
3. Generates PMTiles and versioned manifests.
4. Runs the publish step only when `POSTGRES_IMPORT_ENABLED="1"` or
   `POSTGRES_IMPORT_REQUIRED="1"`. A new dataset is not uploaded yet at that
   point, so it reports `NOT PUBLISHED` and leaves the live city alone.
5. Updates local `pipeline-export/<city>/current.json`.

Approved observations only affect R outputs after a full pipeline refresh.

## Scheduled Dataset Refresh (periodic, versioned, verify-then-promote)

Scores update on a **fixed schedule**, not continuously. This keeps every
published version dated and reproducible, and puts a human checkpoint before
anything new goes live. The infrastructure already exists — `public.pipeline_datasets`
(one `is_active` row per city) and `public.promote_pipeline_dataset(city_id,
dataset_id)` (admin-only). This section documents how to use it deliberately.

### Cadence

- Run the full pipeline **quarterly** (matching the recommended species-reference
  reseed cadence). Do not pursue live/continuous updates.

### Before every scheduled run

- Confirm `SUPABASE_OBSERVATIONS_ENABLED="1"` in the run's environment. If it is
  unset or `"0"`, approved structured surveys are **not** pulled and no
  citizen-submitted data reaches the run — regardless of how much the feature
  has been used. This must be set deliberately for scheduled runs (see
  `.env.example`).

### Refreshing only the iNaturalist records

```bash
cd pipeline && NATUREGAP_CITY=gent Rscript --vanilla 01_ingest/ingest_inat.R
```

It replaces `raw/inat_observations.gpkg` only after a complete download. If a
request keeps failing, or fewer than 99% of the announced records arrive, it
stops with an error and the current file stays. That also stops a full ingest;
run it again. The previous file is kept as
`raw/inat_observations_<its date>.gpkg`. Refresh one city at a time: iNaturalist
asks for at most about one request per second. The next run rebuilds the tiles.

### What each scheduled run does (one combined pass)

1. Re-pull GBIF and iNaturalist records fresh for the run.
2. Pull every structured survey that reached **`approved`** status since the last
   run (requires `SUPABASE_OBSERVATIONS_ENABLED="1"`).
3. Recompute every score from this single combined snapshot.
4. Write the result to a new `pipeline-export/<city>/<dataset-id>/` folder.
   Nothing is published yet.

### Publishing (manual promotion step)

5. An **Approver/Admin** spot-checks the new dataset's numbers against the
   previous active version (a handful of parks; confirm nothing looks broken),
   then uploads and publishes it ("Publish a dataset" above).

   This flips `is_active` to TRUE for that `dataset_id` (and FALSE for the prior
   one) — the actual "publish" step. This is the same Approver role that signs
   off on the structured surveys feeding the run: publishing a dataset and
   approving its input surveys are the same kind of decision.

Datasets are immutable and never hard-deleted; superseded versions simply stop
being active.
