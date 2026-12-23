# Data Contract - R Pipeline, PMTiles, PostGIS, Frontend

This document defines the artefacts produced by `pipeline/06_export/export.R`
and consumed by Supabase Storage, PostgreSQL/PostGIS, and the Next.js frontend.

The production render path is PMTiles. Click-time cell detail is served from
Storage `cell-details` shards, with lightweight PMTiles properties as the
fallback. PostgreSQL/PostGIS remains for observations, surveys, moderation,
and optional pipeline metadata/import compatibility.

## Output Location

Pipeline exports are written under the configured city export directory:

```text
pipeline/data/<CITY_ID>/export/
```

Current implemented upload target:

```text
pipeline-export/<CITY_ID>/
```

Recommended scalable upload target:

```text
pipeline-export/<CITY_ID>/<DATA_VERSION>/
pipeline-export/<CITY_ID>/current.json
```

`CITY_ID` must be stable. It is used in Storage paths and as the prefix for
exported cell IDs.

## Compression

GeoJSON products and cell-detail shards are written **gzipped**, with `.gz`
appended to the logical name (`parks.geojson.gz`). These are text formats that
repeat every key name on every feature, so they compress 20–35x; uncompressed,
a single city's export can exceed the entire Supabase free-tier storage budget.

| File | Compressed |
| --- | --- |
| `cell_attributes.geojson` (and `-part-NNN` chunks) | yes |
| `parks.geojson` | yes |
| `connectivity-network-edges.geojson` (and chunks) | yes |
| `connectivity-network-nodes.geojson` (and chunks) | yes |
| `cell-details/cell-details-NNN.json` | yes |
| `hexgrid.pmtiles` | no — already compressed internally |
| `manifest.json`, `current.json`, `*.manifest.json` | no — see below |
| `park-stats.json`, `top_interventions.json`, `city_layer_stats.json` | no |

Rules:

- **Manifests are never compressed.** They are the bootstrap that tells a
  reader which files exist, so they cannot themselves require knowing how they
  were written. They are a few KB regardless.
- **Upload the bytes as-is.** Supabase Storage serves stored bytes verbatim;
  there is no `Content-Encoding` negotiation to rely on. Do not set that header
  and do not decompress before upload.
- **The `.gz` suffix is the signal to decompress.** Readers key off it:
  `fetchStorageJson` (`src/lib/pipeline-manifest.ts`) pipes through
  `DecompressionStream`, and `read_geojson_text`
  (`pipeline/07_import/import_to_postgres.R`) uses `gzfile()`.
- **Both spellings resolve.** `resolveDatasetFile` prefers a `.gz` manifest
  entry and falls back to the plain name, so datasets published before
  compression keep working unchanged.

Compression is lossless — no rounding, no dropped fields, no coordinate
precision change. Writes are also marginally *faster*, because the I/O saved
outweighs the compression cost.

## `hexgrid.pmtiles`

Canonical 20 m hex rendering artefact for MapLibre.

Produced by:

- `pipeline/06_export/export.R`
- Source: `processed/grid_residuals.gpkg`
- Tool: `tippecanoe`

Required vector tile source-layer:

```text
hexgrid
```

### Sharded tilesets

A city file may set `SHARD_TILES <- "yes"` (see `pipeline/cities/*.R`) when its
tileset cannot be brought under the Storage upload cap by the zoom ladder alone.
The export then writes `hexgrid-shard-01.pmtiles`, `hexgrid-shard-02.pmtiles`, …
instead of `hexgrid.pmtiles`, and the frontend registers one MapLibre source per
shard, each with its own bounds.

Sharding is a publishing step only. Every statistic is computed city-wide before
it runs — one AOI, one hex lattice, one connectivity graph, one set of
`city_layer_stats` percentiles — and cells are partitioned by centroid, so no
cell is duplicated or dropped. Splitting a city into two city configs would not
be equivalent: each config carries its own AOI, its own percentiles (so legends
would disagree across the seam) and its own `CITY_ID`, which is a primary-key
prefix in Supabase.

A sharded export writes no `pmtiles.path` in `manifest.json` and no `hexgrid`
key in `current.json` — only `pmtiles.shards[]` and `hexgridShards[]`. A reader
that does not understand shards therefore fails loudly rather than rendering one
shard as if it were the whole city.

Required feature properties are declared in `PMTILES_REQUIRED_FIELDS`
(`pipeline/06_export/export.R`) and validated before the tiles are written.
That list is authoritative; it currently holds 35 fields. Shape:

```json
{
  "cellId": "porto-1234",
  "parkId": "jardim-da-cordoaria",
  "parkName": "Jardim da Cordoaria",
  "natureGapScore": 31.4,
  "impactScore": 31,
  "expectedRichness": 34.8,
  "ecologicalResidual": 22.4,
  "ecologicalResidualNormalized": 0.62,
  "habitatQuality": 52,
  "observedRichness": 12.4,
  "nObs": 41,
  "corridorImportance": 71,
  "betweennessCentrality": 12,
  "treeCover": 38,
  "canopyHeightIdx": 0.31,
  "heatExposure": 64,
  "trafficExposure": 12,
  "rankStability": 83,
  "meanLst": 31.2,
  "lstIdx": 36,
  "landUseGreen": 45,
  "landUseClass": "tree",
  "interventionRank": 8,

  "natureGapScoreNorm": 0.58,
  "residualNorm": 0.61,
  "expectedNorm": 0.44,
  "habitatQualityNorm": 0.52,
  "corridorImportanceNorm": 0.71,
  "betweennessNorm": 0.12,
  "treeCoverNorm": 0.38,
  "ndviNorm": 0.41,
  "lstNorm": 0.64,
  "disturbanceNorm": 0.55,
  "interventionRankNorm": 0.84
}
```

Scales:

- `habitatQuality`, `corridorImportance`, `betweennessCentrality`, `treeCover`,
  `heatExposure`, `lstIdx`, `landUseGreen`, `trafficExposure`, `rankStability`
  are `0`–`100` integer percentages.

- `trafficExposure` is a road-traffic emissions pressure proxy built from OSM
  geometry (near-road increment, emission-weighted road density, street-canyon
  term). Unlike most fields here it is on a **fixed absolute scale**, so values
  are comparable between cities — but city-wide aggregates of it are not, since
  they depend on what the AOI boundary encloses (Yokohama's AOI is half water,
  giving it a median of 0). It is a demand-side pressure indicator and does not
  feed `habitatQuality` or `interventionRank`. It is **not** an air-quality
  estimate: `pipeline/calibration/lur_coefficients.json` records that the
  traffic-to-NO2 relationship does not transfer between cities.

- `rankStability` is the share of `CONN_ENSEMBLE_R` runs placing the cell in the
  top `RANK_STABILITY_TOP_N` by intervention score. `interventionRank` is a
  single-R result and is highly sensitive to `CONN_MAX_RESISTANCE`, which is
  uncalibrated — no cell in Gent's baseline top-20 survives every value of R.
  Filter the intervention layer on `rankStability`; do not present
  `interventionRank` alone as robust. See
  [methodology.md](methodology.md) section 13.
- The `*Norm` fields are the render-ready companions MapLibre styles directly:
  `[-1, 1]` for the diverging metrics (`natureGapScoreNorm`, `residualNorm`),
  `[0, 1]` for the rest.
- Biodiversity-inference fields (`natureGapScore`, `ecologicalResidual`,
  `observedRichness`, `residualNorm`, `natureGapScoreNorm`,
  `interventionRankNorm`) are zeroed for unsampled cells because vector tiles
  cannot style nulls reliably; the true `null` survives in
  `cell_attributes.geojson` and the `cell-details` shards.
- `isUnsampled` is `true` on unsampled cells and absent on sampled ones (absent
  costs no tile bytes). It is what tells those zeros apart from measured
  values: the frontend draws flagged cells grey as *not assessed* on the
  Nature Gap, residual and intervention layers. Exports generated before
  2026-10-01 lack it, so their unsampled cells render at the ramp's midpoint,
  i.e. as *near expected*.
- `vegFraction` and `ndviTexture` also ride along where CIR NDVI exists. They
  are supplementary, not in the required list.
- Opportunity gap (methodology §15), present when `05_opportunity` ran:
  `expectedSpecies` (expected native species, summed occupancy, 0.1),
  `opportunityGap` (expected species gained in places of the city that are
  alike but greener; negative where those hold fewer of the species expected
  here, absent where there was nothing to compare with; 0.1) and `opportunityGapChecked` (the part of `opportunityGap` from taxon
  groups labelled *checked* in this city, 0.1). Not in the required list.
- `opportunityOnly` is `true` on cells added to the tiles for the opportunity
  layer alone — every cell outside the render filter (mostly built-up cells,
  about half of Porto's gap). They carry `cellId` and the three opportunity
  fields only; every other layer must filter them out. Absent (no bytes) on the
  normal render cells. `counts.renderCells` in the manifest still counts the
  normal render cells; the added ones are
  `metricDefinitions.opportunityGap.opportunityOnlyCells`. Publish a dataset
  carrying them only with a frontend that applies that filter.
- Green focus — the Nature gap layer (methodology §16), present when
  `05_opportunity/green_focus.R` ran, on green cells only — the render cells
  the Tree cover and Vegetation layers draw (`in_render_grid()`):
  `focusClass` (`focus | link | protect | green`), `focusHint` (exposure among
  the city's green places: `low | moderate | high`) and `speciesNearby` (native
  species recorded within `FOCUS_SPECIES_RADIUS_M`, integer). Absent on every
  other cell, which the Nature gap layer leaves transparent. Not in the
  required list. Since 2026-10-07 the `opportunity*` fields above draw the
  *Room to grow* layer.

Constraints:

- CRS: WGS-84 tile coordinates as produced by PMTiles/vector tiles.
- Source-layer name must be exactly `hexgrid`.
- `cellId` must match the same stable ID used in Storage cell-detail shards.
- Properties must stay lightweight.
- Do not include species arrays, pressures, intervention descriptions, or
  other detail-panel JSON in PMTiles.

Frontend consumers:

- `src/components/map/MapView.tsx`
- `src/lib/pmtiles-storage.ts`
- `src/lib/layer-styles.ts`

## `cell_attributes.geojson`

Storage/archive artefact for full per-cell values. It may also be used for
PostGIS import compatibility, but the frontend does not require it in
PostgreSQL.

Produced by:

- `pipeline/06_export/export.R`
- Source: `processed/cell_attributes.gpkg` joined with detail fields from
  `processed/grid_residuals.gpkg`

Used for:

- Archival/debug inspection of full cell outputs
- Optional PostgreSQL import for legacy or operator workflows
- Building sharded Storage detail payloads used by `src/lib/cell-detail.ts`

Required properties include:

```json
{
  "cell_id": "porto-1234",
  "expected_richness": 34.8,
  "effort_corrected_richness": 12.4,
  "survey_effort_units": 5.2,
  "ecological_residual": 22.4,
  "ecological_residual_normalized": 0.62,
  "nature_gap_score": 31.4,
  "impact_score": 31,
  "habitat_quality": 52,
  "habitat_quality_index": 0.52,
  "species_richness_raw": 18,
  "observed_richness": 12.4,
  "max_expected_richness": 350,
  "is_unsampled": false,
  "temporal_bias_flag": false,
  "path_km": 0.18,
  "path_local_m": 182.4,
  "n_obs": 41,
  "n_survey_dates": 5,
  "habitat_potential": "moderate",
  "observer_effort_score": 227.8,
  "taxonomic_diversity": 1.4,
  "corridor_importance": 0.71,
  "intervention_rank": 8,
  "heat_exposure": 0.64,
  "connectivity_score": 0.52,
  "tree_cover": 38,
  "land_use_green": 45,
  "species": [],
  "pressures": [],
  "interventions": []
}
```

Notes on specific fields:

- `expected_richness` is the per-city fitted expectation of
  `effort_corrected_richness` — a quasi-Poisson GLM with a log link and
  `log(effort)` as an offset (`05_residuals/expected_model.R`) — so it is in the
  same units as `observed_richness`, is strictly positive, and has no fixed
  ceiling. Exports before 2026-08-20 used OLS on the pre-divided ratio and clamped
  19.5% of Porto's sampled cells to exactly 0. It is a within-city
  benchmark and **not comparable between cities**. `max_expected_richness` (350)
  is carried for transparency and scales nothing.
- `ecological_residual` is `expected_richness - observed_richness`: positive
  means fewer species recorded than the model predicts. Because expected is a
  fitted value on a log scale, the residual is **not** centred on zero — it is
  positive in 82% of Porto's sampled cells — and it carries no fixed range. Do not apply
  absolute thresholds to it (see docs/methodology.md §7).
- `nature_gap_score` is **within-city relative**: each of its three terms is
  centred on this city's median and scaled by a percentile half-spread
  (`pipeline/score_scaling.R`). Zero means "typical cell for this city", positive
  is worse than typical. The centring parameters are recomputed per run, so
  scores are comparable **within one `dataset_id` only** — not across cities and
  not across dataset versions of the same city. Parameters ship in the manifest
  at `metricDefinitions.natureGapScore.scaling`. See docs/methodology.md §8.
- `status` follows `SCORE_BREAKS` in `pipeline/06_export/export.R`, which matches
  `SCORE_THRESHOLDS` in `src/lib/config.ts`: higher score is worse. Exports
  generated before 2026-08-20 have this **inverted** — every scored Porto park in
  the 2026-08-19 dataset reads `much-better` at a median score of +41.6. Do not
  trust `status` or the score colour from those datasets. A missing score is
  `not-assessed`; exports generated before 2026-10-01 wrote `as-expected`
  instead, which in the 2026-08-26 Porto dataset is 3,440 of 5,254 parks.
- `habitat_quality_index` is the 0–1 index; `habitat_quality` is its 0–100
  integer percentage. Exports generated before 2026-08-20 wrote the percentage
  into **both**, and `habitat_potential` was derived from the percentage against
  0.70/0.40 thresholds, so it reads `high` for every cell in those datasets.
- At **patch** scale, `observed_richness` / `effortCorrectedRichness` is a ratio
  of pooled sums — distinct taxa across the patch's sampled cells over their
  pooled `survey_effort_units` — not an aggregate of the cell-level field, and
  not on the same scale as a hex value. `speciesRichnessRaw` at patch scale is
  the pooled **distinct** count. Exports before 2026-08-20 used an area-weighted
  mean of per-cell ratios and a duplicate-counting sum respectively (1.37×
  inflated on Porto). See docs/methodology.md §6.2.
- `impact_score` is a legacy field, `round(bio_residual_norm * 50)` — the
  biodiversity term of `nature_gap_score` on its own, now on the centred scale.
- `fragmentation_index`, `node_importance`, `edge_density`, `patch_isolation`
  and `patch_size_distribution` exist as columns but are always null; do not
  publish them as values.

`observed_richness` definition:

- `observed_richness = species_richness / survey_effort_units`
- `survey_effort_units = log1p(path_local_m)`
- `path_local_m` is OSM pedestrian path length, in metres, within
  `PATH_RADIUS_M` (40 m) of the cell centroid — not just the length clipped by
  the cell itself. A 20 m hex is ~350 m², so a strict per-cell intersection
  marks a cell one hex off a footway as unsampled; the neighbourhood measure
  does not. `path_km` remains the per-cell intersected length and is exported
  for transparency, but no longer drives effort correction.
- effort is measured in metres. `log1p` of a length in kilometres is inert at
  this cell size (`log1p(x) ≈ x` for `x` ≈ 0.02), which turned the correction
  into division by a near-zero denominator.
- `effort_corrected_richness` is the backwards-compatible canonical alias used
  in residual calculations.
- sampled cells with no observations export `observed_richness = 0`;
  unsampled cells export `observed_richness = null`.
- patch/green-space outputs aggregate this same cell-level field using
  cell-overlap weights; they must not recompute a city-specific variant.

Constraints:

- CRS: WGS-84, EPSG:4326.
- Geometry type: polygon.
- `cell_id` must be unique within a city/version.
- `cell_id` must match PMTiles `cellId`.
- Unsampled cells must preserve `is_unsampled = true` and use null/NA for
  residual inference fields where appropriate.
- `is_unsampled = path_local_m < MIN_PATH_M` (50 m). The floor keeps a stray
  OSM geometry fragment from passing as an access point.
- JSON array fields should be valid arrays, not encoded free text.

Database import:

- Historical rows are stored in `pipeline_cell_attributes` keyed by
  `(city_id, dataset_id, cell_id)`.
- The current app-compatible projection remains `cell_attributes`, updated only
  by `import_pipeline_dataset(...)` / `promote_pipeline_dataset(...)`.
- `dataset_id` is the UTC run identifier in `YYYYMMDDTHHMMSSZ` format.

### `cell-details` focus field

Present when `05_opportunity/green_focus.R` ran, on green cells only. A
JSON-encoded string, like `opportunity`, in the cell-details shards only:

```json
{
  "class": "focus",
  "roles": { "stepping": false, "corridor": false, "bottleneck": false, "thinCorridor": true },
  "steppingPct": null, "corridorImportance": 0.412, "thinCorridorPct": 0.781,
  "speciesNearby": 4, "speciesInCell": 1,
  "heatPct": 0.214, "disturbancePct": 0.305, "exposure": 0.26, "hint": "low",
  "inPark": false
}
```

- `roles`: which connectivity tests passed — the cell's habitat patch is a
  stepping stone (`steppingPct` = its dPC connector percentile, methodology §9b),
  a top corridor cell, on a corridor bottleneck, or thin green among the top
  thin green by `corridorImportance` (`thinCorridorPct`). `null` percentiles: not
  in a patch, or no route through the cell.
- `heatPct` / `disturbancePct`: rank among the city's green cells, 0 = coolest /
  calmest. `exposure` is their mean; `hint` its band.

### `cell-details` opportunity field

Present when `05_opportunity` ran. Each cell's detail carries `opportunity`, a
JSON-encoded string like `species` (the panel parses both). It is added to the
cell-details shards only, not to `cell_attributes.geojson` or the database
(values illustrative):

```json
{
  "expected": 73.37, "gap": 28.62, "gapLow": 16.4, "gapHigh": 40.84, "gapChecked": 2.37,
  "groups": [
    { "group": "bird", "label": "checked", "expected": 30.46, "gap": 0.87,
      "top": ["Regulus ignicapilla", "Aegithalos caudatus", "Turdus philomelos"] },
    { "group": "plant", "label": "mismatch", "expected": 15.22, "gap": 9.68,
      "top": ["Quercus suber", "Digitalis purpurea", "Viburnum tinus"] }
  ],
  "top": ["Quercus suber", "Ischnura graellsii", "Trametes versicolor"],
  "rare": { "count": 30, "species": ["Arenaria montana", "Asplenium quadrivalens"] }
}
```

- `groups[].group`: `bird | mammal | plant | insect | fungi | other` —
  `classify_taxon_group()` labels; `mammal` is every vertebrate but birds,
  `plant` includes mosses and liverworts, `fungi` lichens, and `other` is what
  it leaves unclassified (molluscs, crustaceans, myriapods, worms, algae).
- `groups[].label`: `checked | mismatch | unclear | insufficient`, the group's per-city
  label (methodology §15.4), the same for every cell of the city.
- `gap` and the groups' `gap` can be negative (greener places like this one
  hold fewer of the species expected here) and are `null` where the cell's land
  use had too few greener windows to compare with.
- `gapLow`, `gapHigh`: the 80% range of `gap` (methodology §15.4). `null` where
  nothing greener was compared, including cells already in the greener quarter,
  and absent from exports before it was added. Do not average cells' ranges over
  an area: neighbouring gaps move together. City and group means have their own
  (`summary.gapMean` and `labels.<group>.gapMean` in the manifest).
- `top`: up to three species gaining at least 0.01 in occupancy probability.
- `rare`: native species too rarely recorded to model, found within 125 m of
  the cell; `count` is all of them, `species` up to 10, rarest first.

## `parks.geojson`

Vegetation polygon layer used for park-level click zones and park attribution.

Produced by:

- `pipeline/06_export/export.R`
- Source: `raw/osm_green_spaces.gpkg`, when available

Example:

```json
{
  "type": "FeatureCollection",
  "features": [
    {
      "type": "Feature",
      "properties": {
        "id": "honmoku-sancho",
        "name": "Honmoku Sancho Park",
        "nameJa": "Honmoku Sancho Park",
        "wardId": null
      },
      "geometry": {
        "type": "Polygon",
        "coordinates": [
          [[139.6566, 35.4228], [139.6598, 35.4221], [139.6566, 35.4228]]
        ]
      }
    }
  ]
}
```

Constraints:

- CRS: WGS-84, EPSG:4326.
- Rings must be closed.
- `id` must be stable because PMTiles `parkId` and `park-stats.json` refer to it.
- If OSM names cannot produce an ASCII slug, use a stable fallback ID.

Frontend consumer:

- `src/lib/green-spaces.ts`

## `connectivity-network-edges.geojson` / `connectivity-network-nodes.geojson`

The derived ecological network (see methodology §9a). Produced by
`04_connectivity/network_derive.R`, exported by `06_export/export.R`, served
through `src/app/api/vector/[cityId]/[layer]/route.ts` and validated by
`src/lib/vector-normalization.ts`.

**Edges** are `LineString` sections. A corridor is one or more sections sharing a
`corridorId`: extra sections exist only where the route is genuinely interrupted,
so a break can be marked without the line changing quality class along its length.

| Property | Type | Notes |
| --- | --- | --- |
| `corridorId` | string | `cor_N`. Shared by every section of one corridor. |
| `sectionIndex` | number | 1-based position along the corridor. |
| `kind` | enum | `corridor \| bottleneck`. Unknown values fall back to `corridor`. |
| `strength` | enum | `strongest \| strong \| moderate \| weak` — the whole route's class, carried by every section including bottlenecks. Unknown values fall back to `weak`. |
| `rank` | enum | `primary \| secondary \| minor`, from the node tiers connected. Drives the zoom hierarchy, so unknown values fall back to `minor` (revealed last), never `primary`. |
| `fromNode` / `toNode` | string | `cellId` of the corridor's endpoint nodes. |
| `lengthM` | number | Geometric length of the **whole route**, not of this section. |
| `meanResistance` | number | Effective cost ÷ geometric length, `1`–`CONN_MAX_RESISTANCE`. |
| `meanVegetation` | number | Mean vegetation share (permeability, `0`–`1`) of the route's cells; `strength` is classed on it at `NET_STRENGTH_BREAKS` (0.8 / 0.65 / 0.5). Absent from datasets built before 2026-10-07, whose `strength` was classed on `meanResistance`. |
| `bottlenecks` | number | Count of bottleneck sections on the route. |
| `importance` | number | `0`–`1` route quality derived from `meanResistance`; carries line width. |

**Nodes** are `Point` features, one per habitat core.

| Property | Type | Notes |
| --- | --- | --- |
| `cellId` | string | The 20 m cell the node sits on. |
| `tier` | enum | `major \| secondary \| stepping-stone`. Unknown values fall back to `stepping-stone`. |
| `degree` | number | Corridors meeting at this node, after pruning. |
| `coreCells` | number | Cells in the habitat core this node stands for. |
| `areaHa` | number | Area of that core in hectares — what the tier is derived from. |
| `importance` | number | `corridor_importance` of the node's own cell, `0`–`1`. |

Constraints:

- CRS: WGS-84, EPSG:4326.
- `strength`, `rank`, `kind` and `tier` arrive **pre-classified**; the frontend
  re-derives none of them and buckets unknown values rather than passing them
  through, so a bad value cannot reach a MapLibre `match` expression.
- Sections of one corridor share a vertex at each boundary, so the rendered line
  is continuous.

## `park-stats.json`

Park or analysis-area aggregate statistics.

Produced by:

- `pipeline/06_export/export.R`
- Source: R-computed cell outputs aggregated by park ID

Example:

```json
{
  "jardim-da-cordoaria": {
    "natureGapScore": 31.4,
    "impactScore": 31,
    "habitatQuality": 52,
    "habitatQualityIndex": 0.52,
    "speciesRichnessRaw": 68,
    "observedRichness": 41.2,
    "effortCorrectedRichness": 41.2,
    "expectedRichness": 77.6,
    "maxExpectedRichness": 350,
    "ecologicalResidual": 36.4,
    "status": "much-worse",
    "habitatPotential": "moderate",
    "observerEffortScore": 2.3,
    "taxonomicDiversity": 1.9,
    "species": [
      { "type": "plant", "count": 27 },
      { "type": "bird", "count": 21 },
      { "type": "insect", "count": 13 },
      { "type": "mammal", "count": 5 },
      { "type": "fungi", "count": 2 }
    ],
    "corridorImportance": 71,
    "pressures": ["Low survey effort"],
    "interventions": [
      {
        "id": "porto-1234-rank-8",
        "title": "Create or restore habitat corridor",
        "description": "Ranked #8 for intervention priority.",
        "impact": "medium",
        "category": "corridor"
      }
    ]
  }
}
```

Schema notes:

- `status`: `much-worse | worse | as-expected | better | much-better`, derived
  from `natureGapScore` against `SCORE_THRESHOLDS` (`src/lib/config.ts`) —
  higher score, worse status — or `not-assessed` when `natureGapScore` is null
  (no usable data; not a sixth band)
- patch `expectedRichness` uses total patch area in the species-area law, so it
  is not comparable with the per-hex ceiling of ~53.7
- `fragmentationIndex` is not exported; the underlying field is never computed
- `habitatPotential`: `low | moderate | high`
- `species[].type`: `plant | bird | insect | mammal | fungi`
- `opportunity` (when `05_opportunity` ran): park means of `expected`, `gap` and
  `gapChecked` over the park's cells, as in the tile fields above.
- `interventions[].impact`: `high | medium | low`
- `interventions[].category`: `canopy | corridor | pollinator | water | ground`

Frontend validation:

- `src/lib/data-validation.ts`
- `src/lib/types.ts`

## `top_interventions.json`

Ranked intervention candidate export.

Produced by:

- `pipeline/06_export/export.R`
- Source: `processed/top_interventions.csv`

Use:

- Audit/debugging and future UI features
- Not required for MapLibre rendering
- Not the source of click-time detail once interventions are imported into
  `cell_attributes`

## Storage Manifest Contract

Each city publishes immutable versioned products and a stable active pointer:

```json
{
  "cityId": "yokohama",
  "dataVersion": "20260627T120000Z",
  "generatedAt": "2026-06-27T12:00:00Z",
  "sourceLayer": "hexgrid",
  "files": {
    "hexgrid": "20260627T120000Z/hexgrid.pmtiles",
    "parks": "20260627T120000Z/parks.geojson.gz",
    "parkStats": "20260627T120000Z/park-stats.json",
    "cellAttributes": "20260627T120000Z/cell_attributes.geojson.gz",
    "topInterventions": "20260627T120000Z/top_interventions.json"
  }
}
```

A city with `SHARD_TILES` enabled publishes `hexgridShards` — an array of
archive paths — in place of the single `hexgrid` key.

The frontend discovers active datasets by listing city folders, reading
`current.json`, then resolving products through the versioned `manifest.json`.

## Exported Products

| Product | Producer | Consumer | Contract |
| --- | --- | --- | --- |
| `hexgrid.pmtiles` | `pipeline/06_export/export.R` | MapLibre | Rendering only; source-layer `hexgrid`; required lightweight render fields only |
| `parks.geojson.gz` | `pipeline/06_export/export.R` | Storage frontend | WGS84 polygons, stable `id`, no ecological metrics; gzip |
| `cell_attributes.geojson.gz` | `pipeline/06_export/export.R` | Storage/archive + optional PostgreSQL import | Full ecological cell outputs with `city_id`, `dataset_id`, `generated_at`; gzip |
| `cell-details.manifest.json` + `cell-details/*.json.gz` | `pipeline/06_export/export.R` | Frontend cell detail | Sharded per-cell detail keyed by `cell_id`; shards gzip, manifest plain |
| `park-stats.json` | `pipeline/06_export/export.R` | Frontend detail data | UI statistics generated by R |
| `top_interventions.json` | `pipeline/06_export/export.R` | Audit/debug | Ranked R output, not required for rendering |
| `manifest.json` | `pipeline/06_export/export.R` | Import + frontend discovery | Product paths, counts, source-layer, render fields, database contract, and the per-run fit records: `metricDefinitions.expectedRichness.model`, `.natureGapScore.scaling`, `.ecologicalResidual.window` (λ per scale), `.observedRichness.coverage` (methodology §7.1) and `.opportunityGap` (methodology §15: `computed`, tile and detail field names, settings, data window, per-group `labels` with species, records, well-recorded blocks, the 1 km squares they fall in, ρ and its 95% range (`rhoLow`, `rhoHigh`), and the mean gap over the cells compared with its 80% range (`gapMean`: `mean`, `low`, `high`; the city's total in `summary.gapMean`, with `gapClearShare`, the part of those cells whose whole range is a gain or a loss), `summary` including `checkedGapShare` (the checked groups' part of all change, gains and losses alike, 0–1; each label's `gapShare` likewise), species and rare-species counts, diagnostics including `greenerPlaces` — cells compared, already in the greener quarter, without a match, and match distances; `computed: false` with a reason when the stage did not run) and `.greenFocus` (methodology §16: `computed`, tile and detail field names, `classes` and `classesOutsideParks` counts, `roles` counts, `settings`, median `exposureByClass`, and `tests` — effort, robustness and species-radius; `computed: false` with a reason when the stage did not run) |
| `current.json` | `pipeline/06_export/export.R` | Frontend discovery | Stable pointer to the active immutable version |

## Optional PostgreSQL Import Contract

The frontend does not require `cell_attributes` rows for map rendering or cell
detail when Storage `current.json`, PMTiles, and `cell-details` shards are
available.

`pipeline/07_import/import_to_postgres.R` reads the versioned manifest and calls:

```sql
public.import_pipeline_dataset(
  city_id,
  dataset_id,
  generated_at,
  storage_prefix,
  manifest_path,
  source_layer,
  cell_attributes_geojson,
  green_spaces_geojson,
  activate
)
```

The SQL function:

- validates `dataset_id` format;
- validates FeatureCollection shape;
- rejects missing geometries;
- rejects missing or duplicate `cell_id` values;
- rejects missing or duplicate green-space IDs;
- upserts `pipeline_datasets`;
- upserts immutable `pipeline_cell_attributes`;
- upserts immutable `pipeline_green_spaces`;
- promotes active `cell_attributes` and `green_spaces` when `activate = true`.

Re-running the same import for the same `(city_id, dataset_id)` is repeatable:
rows are updated in place and no duplicates are created.

## Observation Import Contract For R

Approved app observations must be exported into R before citizen science can
affect model outputs.

Required logical fields:

| Field | Description |
| --- | --- |
| `observation_id` | Stable source record ID |
| `observation_source` | `inat`, `gbif`, `quick_sighting`, or `structured_survey` |
| `taxon_name` | Scientific or reference taxon name used for richness |
| `taxon_group` | App taxon group |
| `observed_on` | Observation date |
| `geometry` or `lng`/`lat` | Raw point location |
| `gps_accuracy_m` | GPS accuracy for weighting/quality |
| `cell_id` | Existing app cell assignment, nullable |
| `survey_id` | Parent structured survey, nullable |
| `survey_duration_seconds` | Structured-survey effort, nullable |
| `structured_effort_weight` | Higher structured-survey weight, nullable |
| `habitat_indicators` | Structured-survey habitat indicators, nullable JSON |
| `review_status` | Moderation status |
| `has_pending_or_confirmed_flag` | Exclusion flag |

Only approved records are exported to R. Rejected, submitted, flagged-review,
and records with pending or confirmed quality flags are excluded from analytical
calculations.

Implemented workflow:

- PostgreSQL exposes `pipeline_observations_export`, readable by the pipeline's
  database role only. It exports identified species only, surveys only from
  approved survey points, and `observer_id` as a pseudonym (`app:` + md5 of the
  account id) — never an account id (methodology §3).
- `pipeline/01_ingest/export_supabase_observations.R` reads that view and
  writes `raw/supabase_observations.gpkg`.
- `pipeline/02_habitat/process_tile.R` reads this file alongside iNaturalist and
  GBIF during the tiled observation pass (`03_observations/observation_layer.R`
  then contract-checks the result).
- The export step runs only when `SUPABASE_OBSERVATIONS_ENABLED="1"` (or
  `SUPABASE_OBSERVATIONS_REQUIRED="1"`) is set for the run.
- `observation_source = quick_sighting` is presence-only and receives
  `observation_weight = 0`.
- `observation_source = structured_survey` receives `observation_weight = 3`;
  anything else defaults to `1`.

## Metric Semantics

`ecological_residual`:

```text
expected_richness - observed_richness
```

- Raw backend analytics value — a gap, not a surplus.
- **Positive** means field-observed richness is **below** model expectation
  (pressure, restoration candidate).
- **Negative** means field-observed richness is above model expectation.
- Same orientation at patch level (`pipeline/05_patch/patch_aggregation.R`).

`ecological_residual_normalized`:

```text
(ecological_residual - city_mean(ecological_residual)) /
city_stddev(ecological_residual)
```

- City-wise standardized residual, exported for analytics and detail panels.
- Stored backend values are not clamped.

`residualNorm` / `natureGapScoreNorm`:

```text
norm_diverging(x) = clamp(x / max(|p10(x)|, |p90(x)|), -1, 1)
```

- The render fields MapLibre actually styles for the residual and Nature Gap
  layers. `ecological_residual_normalized` is **not** used for styling.
- `src/lib/layer-styles.ts` colours `+1` red and `-1` green, following the sign
  convention above.

`natureGapScore`:

- Decision score: `0.50 * clamp(residual / max|residual|, -1, 1)
  + 0.30 * (1 - habitat_quality) + 0.20 * (1 - corridor_importance)`, ×100.
- **Positive** means ecosystem under pressure.
- **Negative** means ecological surplus.
- Range `[-50, +100]`; band edges live in `SCORE_THRESHOLDS`
  (`src/lib/config.ts`).

`impactScore`:

- Legacy field: `round(clamp(residual / max|residual|, -1, 1) * 50)`, i.e. the
  biodiversity term of `natureGapScore` alone. Prefer `natureGapScore`.

Do not use one field as an alias for another.

## Local Development Data

Local/static files may be used as demo fixtures only. Production rendering and
detail lookup use Supabase Storage.

| Layer | Current production source | Local/demo source |
| --- | --- | --- |
| 20 m hex rendering | `hexgrid.pmtiles` in Supabase Storage | none guaranteed |
| Cell detail | `cell-details` shards in Supabase Storage + PMTiles clicked-feature properties | PMTiles properties fallback only |
| Park polygons | `parks.geojson` in Supabase Storage | `src/data/green-spaces.json` if used |
| Park stats | `park-stats.json` in Supabase Storage | `src/data/park-stats.json` |

The canonical frontend types are in `src/lib/types.ts`,
`src/lib/cell-detail.ts`, and `src/lib/green-spaces.ts`.
