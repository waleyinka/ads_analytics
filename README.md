# Marketing Ads Analytics

dbt project that unifies paid marketing data from **Facebook Ads** and **Snapchat Ads** into one tested, documented model on Databricks, with CI/CD on GitHub Actions.

- **dbt project:** [`dbt/`](dbt/)
- **Warehouse:** Databricks (Unity Catalog)
- **Tooling:** [uv](https://docs.astral.sh/uv/) for Python deps, sqlfluff for SQL linting, [Elementary](https://www.elementary-data.com/) for data observability
- **Docs site:** https://waleyinka.github.io/ads_analytics/ (dbt docs) and https://waleyinka.github.io/ads_analytics/elementary/ (Elementary report)
- **Owner:** [@waleyinka](https://github.com/waleyinka)

---

## Contents

- [Repository layout](#repository-layout)
- [What the project contains](#what-the-project-contains)
  - [Sources](#sources)
  - [Models](#models)
  - [Macros](#macros)
  - [Seeds](#seeds)
  - [Tests](#tests)
  - [Exposures](#exposures)
  - [Packages](#packages)
- [Using the data](#using-the-data)
- [Environments](#environments)
- [One-time Databricks setup](#one-time-databricks-setup)
- [Local development](#local-development)
- [Development workflow](#development-workflow)
- [CI/CD](#cicd)
  - [Continuous Integration (pull requests)](#continuous-integration-pull-requests)
  - [CI teardown](#ci-teardown)
  - [Deploy to Production](#deploy-to-production)
  - [Docs site](#docs-site)
  - [Secrets and settings](#secrets-and-settings)
- [Conventions](#conventions)
- [License](#license)

---

## Repository layout

```
.
├── .github/
│   └── workflows/
│       ├── ci.yml              # pull requests: dbt build in a PR schema, then SQL lint
│       ├── ci_teardown.yml     # PR closed: drop that PR's schemas
│       └── deploy.yml          # push to main / manual: prod build, publish docs + Elementary
├── setup/
│   ├── 01.catalogs.sql         # Unity Catalog catalogs and raw schema
│   └── 02_grants.sql           # grants for the service principal and developers
├── .env.example                # local environment variables template
├── .sqlfluff / .sqlfluffignore # SQL lint rules (dbt templater, Databricks dialect)
├── pyproject.toml / uv.lock    # Python deps: dbt-databricks, Elementary, sqlfluff
├── .python-version             # 3.12
└── dbt/                        # the dbt project
    ├── dbt_project.yml
    ├── profiles.yml            # targets: dev, ci, prod (+ elementary profile)
    ├── packages.yml / package-lock.yml
    ├── macros/
    ├── models/
    │   ├── _docs/              # doc blocks: project overview, metric definitions
    │   ├── staging/
    │   │   ├── facebook/
    │   │   └── snapchat/
    │   ├── intermediate/
    │   └── marts/
    │       ├── dim/
    │       ├── facts/
    │       └── reporting/
    ├── seeds/                  # fx_rates.csv (ECB EUR/USD rates)
    └── tests/                  # singular tests
```

---

## What the project contains

### Sources

Both platforms were loaded once, as a historical export, into `marketing_data.ads_raw`. There is no freshness check, because no new data arrives. Every source table has an Elementary `schema_changes` test that warns if the export adds, drops or retypes a column.

**`facebook_ads`** ([`_facebook_ads__sources.yml`](dbt/models/staging/facebook/_facebook_ads__sources.yml)): covers 2025-01-01 to 2025-12-31. Spend is in each account's own currency (USD or EUR).

| Source table | Physical table | Grain |
|---|---|---|
| `accounts` | `facebook_ads_accounts` | One row per ad account. The only place the spend currency is recorded |
| `campaigns` | `facebook_ads_campaigns` | One row per campaign |
| `ad_groups` | `facebook_ads_ad_groups` | One row per ad group (ad set) |
| `ads` | `facebook_ads_ads` | One row per ad |
| `ad_stats` | `facebook_ads_ad_stats` | One row per ad and day |

**`snapchat_ads`** ([`_snapchat_ads__sources.yml`](dbt/models/staging/snapchat/_snapchat_ads__sources.yml)): covers 2024-01-01 to 2024-12-02. All spend is in EUR. There is no account table.

| Source table | Physical table | Grain |
|---|---|---|
| `campaigns` | `snapchat_ads_campaigns` | One row per campaign |
| `ad_groups` | `snapchat_ads_ad_groups` | One row per ad group **version** (a few ad groups have two) |
| `ads` | `snapchat_ads_ads` | One row per ad |
| `ad_stats` | `snapchat_ads_ad_stats` | One row per ad, day and country |

### Models

Data flows `raw (ads_raw)` → `staging` (clean, typed, 1:1 with sources) → `intermediate` (enrich, re-grain, combine, convert currency) → `marts` (facts, dimensions, reporting).

| Layer | Model | Materialization | Description |
|---|---|---|---|
| staging | `stg_facebook_ads__accounts` | view | Facebook ad accounts, cleaned and typed |
| staging | `stg_facebook_ads__campaigns` | view | Facebook campaigns |
| staging | `stg_facebook_ads__ad_groups` | view | Facebook ad groups (ad sets) |
| staging | `stg_facebook_ads__ads` | view | Facebook ads |
| staging | `stg_facebook_ads__ad_stats` | view | Facebook daily ad stats. Text `'null'` values cast to numbers; empty rows dropped |
| staging | `stg_snapchat_ads__campaigns` | view | Snapchat campaigns |
| staging | `stg_snapchat_ads__ad_groups` | view | Snapchat ad groups, latest version per ad group |
| staging | `stg_snapchat_ads__ads` | view | Snapchat ads |
| staging | `stg_snapchat_ads__ad_stats` | view | Snapchat daily ad stats by country |
| intermediate | `int_snapchat_ads__ad_stats_daily` | ephemeral | Snapchat stats summed across countries |
| intermediate | `int_facebook_ads__ad_stats_enriched` | view | Facebook stats with campaign, ad group and currency. Grain: ad × day |
| intermediate | `int_snapchat_ads__ad_stats_enriched` | view | Snapchat stats with ad group and campaign. Grain: ad × day |
| intermediate | `int_fx_rates__daily` | view | Daily FX rates to EUR, weekend and holiday gaps forward-filled |
| intermediate | `int_ads__ad_stats_unioned` | view | Both platforms' stats, spend converted to EUR. Grain: platform × ad × day |
| intermediate | `int_ads__campaigns_unioned` | view | Campaigns from both platforms. Grain: platform × campaign |
| marts | `dim_campaign` | table | One row per platform and campaign, with `has_spend` flag |
| marts | `dim_date` | table | One row per day, 2024-01-01 to 2025-12-31 (731 rows) |
| marts | `fct_ad_performance_daily` | incremental (merge) | Daily ad performance, both platforms. Grain: platform × ad × day |
| marts | `marketing_performance_daily` | table | Analysis-ready performance with CTR, CPC and CPM. Grain: platform × campaign × day |

Lineage:

```
Stats
  stg_facebook_ads__ad_stats ─► int_facebook_ads__ad_stats_enriched ──────────────────────┐
  stg_snapchat_ads__ad_stats ─► int_snapchat_ads__ad_stats_daily ─► int_snapchat_ads__ad_stats_enriched ─┤
  seed fx_rates ─► int_fx_rates__daily ───────────────────────────────────────────────────┤
                                                                                          ▼
                                                     int_ads__ad_stats_unioned ─► fct_ad_performance_daily

Campaigns
  stg_*__campaigns ─► int_ads__campaigns_unioned ─► dim_campaign   (+ ad stats, for has_spend)

Reporting
  fct_ad_performance_daily + dim_campaign + dim_date ─► marketing_performance_daily
```

The `*_enriched` models also join the ads, ad group and (Facebook) account staging models.

The dbt docs site has the full interactive lineage graph.

#### `fct_ad_performance_daily` (incremental)

The fact table uses `incremental_strategy='merge'` on `ad_performance_key` (a hash of platform, ad ID and date). Each incremental run reprocesses the last `lookback_days` days (default `3`), so restated platform numbers replace old values instead of being appended. It uses `on_schema_change='fail'`: when you add or change a column, rebuild it with `--full-refresh`.

### Macros

| Macro | Purpose |
|---|---|
| [`generate_schema_name`](dbt/macros/generate_schema_name.sql) | On `prod`, uses the custom schema as-is (`marts`). On `dev` and `ci`, prefixes it with the target schema (`dbt_<you>_marts`, `ci_pr_42_marts`), so every developer and every PR is isolated. |
| [`drop_ci_schemas(schema_name)`](dbt/macros/drop_ci_schemas.sql) | Drops a PR's schemas: `<schema_name>` and `<schema_name>_*`. Runs `DROP SCHEMA ... CASCADE`, so it refuses to run unless the target is `ci` **and** the name starts with `ci_pr_`. Used by CI and CI teardown. |

### Seeds

| Seed | Description |
|---|---|
| [`fx_rates`](dbt/seeds/fx_rates.csv) | ECB daily EUR reference rates, USD series, 2024-01-02 to 2025-12-31 (working days only). `units_per_eur` is how many USD equal 1 EUR, so `spend_eur = spend / units_per_eur`. Gaps are forward-filled in `int_fx_rates__daily`, which also adds EUR at rate 1.0. |

The date range of `int_fx_rates__daily` and `dim_date` is set by the `fx_start_date` and `fx_end_date` vars in [`dbt_project.yml`](dbt/dbt_project.yml). `fx_end_date` is **exclusive**.

### Tests

- **Generic tests** in each model's and source's `.yml`: `unique`, `not_null`, `accepted_values`, `relationships`, plus `dbt_utils` (grain checks with `unique_combination_of_columns`, `accepted_range`, `expression_is_true`) and `dbt_expectations` (e.g. `dim_date` must have exactly 731 rows).
- **Elementary `schema_changes`** on every source table (severity `warn`).
- **Singular test** [`assert_fct_spend_reconciles_to_raw`](dbt/tests/assert_fct_spend_reconciles_to_raw.sql): fails if total spend per platform in `fct_ad_performance_daily` differs from raw by more than 1 cent. This proves no filter, join, union or merge dropped or duplicated money.
- **Unit test** [`test_ratios_sum_before_divide_and_null_on_zero`](dbt/models/marts/reporting/_reporting__unit_tests.yml): checks `marketing_performance_daily` computes CPC as total spend / total clicks (not an average of per-ad CPCs), and returns NULL ratios when impressions or clicks are 0. Unit tests run in CI only; production excludes them.

### Exposures

Declared in [`_exposures.yml`](dbt/models/marts/_exposures.yml), so the downstream consumers appear in the lineage graph:

| Exposure | Type | Depends on |
|---|---|---|
| `marketing_performance_dashboard` | dashboard (planned) | `marketing_performance_daily`, `dim_date` |
| `marketing_ai_agent` | application | `marketing_performance_daily`, `dim_campaign` |

### Packages

`dbt-labs/dbt_utils`, `elementary-data/elementary` and `metaplane/dbt_expectations` (see [`packages.yml`](dbt/packages.yml); exact versions pinned in `package-lock.yml`).

---

## Using the data

Which model to query:

| Question | Use |
|---|---|
| Spend, clicks, CTR/CPC/CPM by campaign or platform | `marketing_performance_daily` (platform × campaign × day) |
| Ad-level detail or custom aggregation | `fct_ad_performance_daily` (platform × ad × day) |
| Campaign names and accounts | `dim_campaign` |
| Week, month, quarter | `dim_date` |

Things to know before querying:

- **Currency:** `spend` is in the account's own currency (`currency_code`); Facebook accounts are USD or EUR. Use **`spend_eur`** for any total across accounts or platforms.
- **Coverage:** Facebook covers 2025-01-01 to 2025-12-31; Snapchat covers 2024-01-01 to 2024-12-02. The platforms don't overlap in time, so a platform comparison is a comparison of different years.
- **Ratios:** CTR, CPC and CPM are valid only at the grain of the model they're in. For any other grouping, recompute from sums (e.g. `sum(spend_eur) / sum(clicks)`). Never average them. They're NULL when the denominator is 0.
- **Clicks:** the platforms omit zero values, so missing clicks are stored as 0. `is_clicks_reported` says whether the source actually had a value.
- **Joining campaigns:** campaign IDs are only unique within a platform. Join on `campaign_key`, not `campaign_id`.
- **Campaigns without spend:** `dim_campaign` includes campaigns that never spent. Filter on `has_spend = true` for those in the performance data.

Table and column descriptions are persisted to Unity Catalog as comments (`persist_docs`), so they're also visible in Databricks Catalog Explorer.

---

## Environments

All targets use the same Databricks workspace and SQL warehouse.

| Target | Used by | Auth | Catalog | Schemas |
|---|---|---|---|---|
| `dev` | You, locally | Personal access token | `$DBT_DEV_CATALOG` (default `marketing_data`) | `$DBT_DEV_SCHEMA_<layer>`, e.g. `dbt_omowale_staging` |
| `ci` | CI on pull requests | Personal access token (repo secret) | `marketing_data` | `ci_pr_<PR number>_<layer>`, e.g. `ci_pr_42_marts` |
| `prod` | Deploy to production | Service principal (OAuth M2M) | `$DBT_PROD_CATALOG` (`marketing_prod`) | `<layer>` as-is |

Where each layer lands:

| Layer | dev | ci | prod |
|---|---|---|---|
| `models/staging` | `<dev schema>_staging` | `ci_pr_<n>_staging` | `staging` |
| `models/intermediate` | `<dev schema>_intermediate` | `ci_pr_<n>_intermediate` | `intermediate` |
| `models/marts` | `<dev schema>_marts` | `ci_pr_<n>_marts` | `marts` |
| Seeds | `<dev schema>_seeds` | `ci_pr_<n>_seeds` | `seeds` |
| Elementary | `<dev schema>_elementary` | `ci_pr_<n>_elementary` | `elementary` |

Raw data always stays in `marketing_data.ads_raw`. Only the service principal writes to `marketing_prod`.

The separate `elementary` profile in [`profiles.yml`](dbt/profiles.yml) is used only by the `edr` CLI to generate the Elementary report. It points at the schema where Elementary stores run and test results.

---

## One-time Databricks setup

Run these once in a Databricks SQL editor, as a user who can create catalogs:

1. [`setup/01.catalogs.sql`](setup/01.catalogs.sql): creates `marketing_data`, `marketing_data.ads_raw` and `marketing_prod`.
2. Load the raw Facebook and Snapchat exports into `marketing_data.ads_raw`, using the physical table names in [Sources](#sources).
3. Create a service principal for production (Settings → Identity and access → Service principals) and generate an OAuth secret for it.
4. [`setup/02_grants.sql`](setup/02_grants.sql): replace the service principal ID and the developer email with your own, then run it. It gives:
   - the service principal read access to `ads_raw`, and `CREATE SCHEMA` on `marketing_prod` (it then owns the prod schemas it creates);
   - developers read-only access to `marketing_prod`;
   - optionally, an `analysts` group read access (commented out).

---

## Local development

### 1. Prerequisites

- [uv](https://docs.astral.sh/uv/getting-started/installation/)
- Python 3.12+ (uv installs it for you from `.python-version`)
- A Databricks personal access token, and the workspace host and SQL warehouse HTTP path

### 2. Install dependencies

From the repo root:

```bash
uv sync
```

This creates `.venv` with dbt-databricks, Elementary and (dev group) sqlfluff. Prefix commands with `uv run`, or activate the venv.

### 3. Set environment variables

Copy [`.env.example`](.env.example) to `.env` (git-ignored), fill in your values, and load it into your shell:

```bash
cp .env.example .env
# edit .env, then:
set -a && source .env && set +a
```

| Variable | Required | Description |
|---|---|---|
| `DATABRICKS_HOST` | Yes | Workspace host, without `https://` |
| `DATABRICKS_HTTP_PATH` | Yes | SQL warehouse HTTP path (SQL Warehouses → your warehouse → Connection details) |
| `DATABRICKS_TOKEN` | Yes | Your personal access token |
| `DBT_DEV_CATALOG` | No | Catalog to build into (default `marketing_data`) |
| `DBT_DEV_SCHEMA` | Yes | Your schema prefix, e.g. `dbt_<your_name>` |
| `DBT_PROJECT_DIR`, `DBT_PROFILES_DIR` | Yes | `dbt`, so you can run dbt from the repo root |
| `DBT_CI_SCHEMA` | For linting | Used by sqlfluff, which renders SQL with the `ci` target. Set it to your schema prefix |

The production variables (`DATABRICKS_CLIENT_ID`, `DATABRICKS_CLIENT_SECRET`, `DBT_PROD_CATALOG`) are only set in GitHub Actions; leave them out locally.

> Never commit tokens. `.env` and `.env.prod` are in `.gitignore`.

### 4. Run dbt

```bash
uv run dbt deps
uv run dbt debug
uv run dbt build
```

Useful variations:

```bash
uv run dbt build --select stg_facebook_ads__ad_stats+         # a model and everything downstream
uv run dbt build --select staging.snapchat                    # everything in a folder
uv run dbt build --select fct_ad_performance_daily --full-refresh
uv run dbt build --select fct_ad_performance_daily --vars '{lookback_days: 7}'
uv run dbt test --select test_type:unit                       # unit tests only
uv run dbt docs generate && uv run dbt docs serve
```

### 5. Elementary report

Elementary's tables must exist before its tests run, so create them once (and again after upgrading the package):

```bash
uv run dbt run --select elementary
```

Then, after a `dbt build`, generate the report from your dev results:

```bash
uv run edr report --project-dir dbt --profiles-dir dbt --profile-target dev
```

### 6. Lint SQL

sqlfluff uses the dbt templater with the **`ci`** target (see [`.sqlfluff`](.sqlfluff)), so it needs the Databricks variables above plus `DBT_CI_SCHEMA` (set in `.env`):

```bash
uv run sqlfluff lint dbt/models
uv run sqlfluff fix dbt/models
```

---

## Development workflow

1. Branch off `main` (e.g. `feat/...`, `fix/...`, `docs/...`) and make your changes.
2. Build and test locally against your `dev` schemas.
3. Push and open a PR into `main`. **CI** builds and tests the whole project in that PR's own schemas, then lints the SQL.
4. Download the `dbt-docs-pr-<n>` artifact from the CI run to review the docs for your change.
5. Merge. **Deploy to production** runs on the merge to `main`, and **CI teardown** drops the PR's schemas. The branch is deleted automatically.

---

## CI/CD

| Workflow | Trigger | Target | What it does |
|---|---|---|---|
| [CI](.github/workflows/ci.yml) | PR into `main` opened or updated | `ci` | Full `dbt build` in `ci_pr_<n>_*` schemas, docs artifact, then sqlfluff lint |
| [CI teardown](.github/workflows/ci_teardown.yml) | PR closed (merged or not) | `ci` | Drops the PR's `ci_pr_<n>` schemas |
| [Deploy to production](.github/workflows/deploy.yml) | Push to `main`, or manual run | `prod` | Full `dbt build` (no unit tests), publishes dbt docs and Elementary report to GitHub Pages |

All workflows install dependencies with `uv sync --frozen`, so they use the exact versions in `uv.lock`.

### Continuous Integration (pull requests)

Triggered on every PR into `main`. A new push to the same PR cancels the previous run.

**`dbt build (CI)` job:**

1. `uv sync --frozen`, `dbt deps`, and `dbt debug --target ci` to check the connection.
2. **Start from empty PR schemas:** `drop_ci_schemas` drops anything left from earlier pushes, so every run builds from scratch (no stale incremental tables or schema-change failures).
3. `dbt run --select elementary` to create Elementary's tables.
4. `dbt build --target ci`: every seed, model, data test and unit test.
5. `dbt docs generate --static` and upload `static_index.html` as the **`dbt-docs-pr-<n>`** artifact. Runs even if the build failed.

**`SQL lint` job** (after the build, so the CI tables exist and sqlfluff renders the incremental branch of `fct_ad_performance_daily`):

- `sqlfluff lint dbt/models` on **all** models. Any violation fails the check.

### CI teardown

Triggered when a PR is closed, merged or not. Runs `drop_ci_schemas` for `ci_pr_<n>`, so PR schemas don't pile up in `marketing_data`.

### Deploy to Production

Triggered on every push to `main` (i.e. each merged PR), or manually from **Actions → Deploy to production → Run workflow**. Runs never overlap: they queue on the `production` concurrency group, and a queued run doesn't cancel one in progress.

**`dbt build (prod)` job** (GitHub environment `production`, which holds the service principal secrets):

1. `uv sync --frozen`, `dbt deps`.
2. `dbt debug --target prod`: checks the service principal can connect.
3. `dbt run --select elementary`: creates or updates Elementary's tables.
4. `dbt build --target prod --exclude-resource-type unit_test`. Unit tests check SQL logic against fake data; they already ran in CI and add nothing in prod.
5. Even if the build fails: create `site/`, generate static dbt docs and the Elementary report (last 30 days), assemble them into one site and upload it for GitHub Pages.

**`Publish docs + Elementary report` job** (GitHub environment `github-pages`):

- Deploys the site to GitHub Pages. Runs even if the build failed, so the Elementary report shows what went wrong.

### Docs site

| Report | Link |
|---|---|
| dbt docs (models, columns, tests, lineage) | https://waleyinka.github.io/ads_analytics/ |
| Elementary (test results, run history, last 30 days) | https://waleyinka.github.io/ads_analytics/elementary/ |

Both are refreshed by every production deploy. GitHub Pages must be set to **Source: GitHub Actions** (Settings → Pages).

### Secrets and settings

Configured under **Settings → Secrets and variables → Actions** and **Settings → Environments**:

| Name | Type | Scope | Used for |
|---|---|---|---|
| `DATABRICKS_HOST` | Secret | Repository | Workspace host (all workflows) |
| `DATABRICKS_HTTP_PATH` | Secret | Repository | SQL warehouse HTTP path (all workflows) |
| `DATABRICKS_TOKEN` | Secret | Repository | Personal access token for the `ci` target (CI, CI teardown) |
| `DATABRICKS_CLIENT_ID` | Secret | Environment `production` | Service principal OAuth client ID (`prod` target) |
| `DATABRICKS_CLIENT_SECRET` | Secret | Environment `production` | Service principal OAuth secret (`prod` target) |
| `DBT_PROD_CATALOG` | Variable | Environment `production` | Production catalog, `marketing_prod` |

The deploy job deliberately has **no** `DATABRICKS_TOKEN`, so the Databricks SDK never sees two auth methods at once.

Both credentials expire: the personal access token and the service principal's OAuth secret. When CI fails with `Invalid access token`, or deploy fails with `invalid_client: Client authentication failed`, generate a new one in Databricks and update the secret:

```bash
gh secret set DATABRICKS_TOKEN                               # CI
gh secret set DATABRICKS_CLIENT_SECRET --env production      # deploy
gh secret set DATABRICKS_CLIENT_ID --env production          # if the client ID changed too
```

Repository settings: **Automatically delete head branches** is on, so merged PR branches are removed from GitHub.

---

## Conventions

- **Naming:**
  - `stg_<source>__<entity>`: staging, one model per source table (e.g. `stg_facebook_ads__ad_stats`).
  - `int_<source or domain>__<entity>_<verb>`: intermediate (e.g. `int_ads__ad_stats_unioned`).
  - `dim_` / `fct_`: dimensions and facts in `marts/`; reporting models in `marts/reporting/`.
  - Each folder's models are documented in a `_<folder>__models.yml` file, and sources in `_<source>__sources.yml`.
- **Every model and source column has a description.** Shared definitions (spend, CTR, `campaign_key`, …) live as doc blocks in [`models/_docs/metrics.md`](dbt/models/_docs/metrics.md) and are reused with `'{{ doc("spend_eur") }}'`.
- **Every model has a grain test**, usually `dbt_utils.unique_combination_of_columns` on its grain columns.
- **SQL style:** enforced by sqlfluff ([`.sqlfluff`](.sqlfluff)): Databricks dialect, dbt templater, 120-character lines, lowercase keywords, functions, literals and types, aligned `as` aliases. `ST06` (column order) is excluded; `year`, `quarter` and `month` are allowed as column names.
- **Money:** keep spend in its original currency (`spend` + `currency_code`) and add a converted `spend_eur`. Never sum `spend` across currencies.
- **Ratios:** compute from summed totals at the model's grain, and return NULL rather than 0 when the denominator is 0.

---

## License

[MIT](LICENSE)
