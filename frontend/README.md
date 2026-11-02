# Frontend — Disaster Intelligence Platform

Vite + React 19 + TypeScript + Tailwind v4, TanStack Query, Recharts.

## Run it

Three things must be up, in order:

```bash
docker compose up -d                                        # 1. Postgres
cd backend  && .venv/bin/uvicorn app.main:app --port 8000   # 2. API
cd frontend && npm install && npm run dev                   # 3. UI
```

Open **<http://localhost:5173>**.

Vite proxies `/api/*` to `http://127.0.0.1:8000`, so the browser only ever sees one
origin and CORS never comes up in dev. Point at a deployed API with
`VITE_API_BASE=https://… npm run dev`.

```bash
npm run typecheck   # tsc, no emit
npm run build       # production bundle into dist/
```

## Folder structure

```
frontend/
├── index.html                  Vite entry; mounts <div id="root">
├── package.json                deps + scripts (dev / build / typecheck)
├── vite.config.ts              dev-server PROXY /api -> :8000, and the
│                               manualChunks split that keeps Recharts out
│                               of the pages that don't chart
├── tsconfig.json               strict TS, no emit (Vite does the building)
└── src/
    ├── main.tsx                app bootstrap: QueryClient (retry/staleTime
    │                           policy) + BrowserRouter + <App/>
    ├── App.tsx                 route table; every route nests in <Layout/>
    ├── index.css               Tailwind v4 entry (@import "tailwindcss")
    ├── vite-env.d.ts           types VITE_API_BASE
    │
    ├── api/                    ── everything that talks to the backend ──
    │   ├── client.ts           fetch wrapper. Drops empty params (so
    │   │                       `state=` never 422s), unwraps FastAPI's
    │   │                       `detail` into a readable message, throws
    │   │                       ApiError carrying the status code.
    │   ├── types.ts            hand-written mirrors of every response.
    │   │                       Hand-written on purpose: typing the
    │   │                       `disclosures` object explicitly makes
    │   │                       dropping a caveat a COMPILE ERROR.
    │   └── hooks.ts            one TanStack Query hook per endpoint.
    │                           Reference data (states/categories) is
    │                           staleTime:Infinity; list views use
    │                           keepPreviousData so tables don't flash.
    │
    ├── components/             ── reused across pages ──
    │   ├── Layout.tsx          header, nav, footer, coverage strip
    │   ├── DataState.tsx       THE loading / error / empty wrapper. Every
    │   │                       query goes through it, so "never render a
    │   │                       blank screen" is structural. Distinguishes
    │   │                       a 422 (your filters) from a 500 (the API).
    │   ├── Disclosure.tsx      DisclosurePanel renders the API's
    │   │                       `disclosures`; EstimatedBadge marks a
    │   │                       carried-forward population denominator.
    │   ├── Filters.tsx         StateSelect, CountySelect (the state->county
    │   │                       cascade), CategorySelect, YearRange,
    │   │                       NumberField, FilterPanel shell.
    │   └── CountyMap.tsx       Leaflet bubble map. Uses the centroids the
    │                           API already returns — no GeoJSON file, so
    │                           shapes can never drift from the data.
    │
    ├── lib/
    │   ├── format.ts           usd / num / perCapita / dateOnly, the
    │   │                       METRICS table (label, unit, plain-English
    │   │                       hint). `perCapita` takes a unit because
    │   │                       "events per 100k" is a COUNT, not money.
    │   └── useUrlState.ts      filters <-> query string. Makes Back work
    │                           and every filtered view a shareable link.
    │
    └── pages/                  ── one per route ──
        ├── Home.tsx            coverage summary + what the data omits
        ├── Rankings.tsx        metric picker, filters, table OR map,
        │                       per-capita toggle, "All counties"
        ├── Trends.tsx          nation/state/county scope, 4 measures,
        │                       area/line/bar, category breakdown, log axis
        ├── Explorer.tsx        cascade + thresholds, SERVER-side sort,
        │                       keyset/offset paging, event detail modal
        ├── Compare.tsx         2-5 counties or categories, one chart per
        │                       measure, per-capita comparability warning
        └── CountyDetail.tsx    profile: storms and FEMA, never summed;
                                switchable damage/events/deaths/injuries
```

## Pages

| route | what it does |
| :-- | :-- |
| `/` | coverage summary + what the data does *not* cover |
| `/rankings` | metric picker, state/category filters, top-N, per-capita toggle |
| `/trends` | nation/state/county scope, 4 measures, area/line/bar, category breakdown |
| `/explorer` | state→county cascade, thresholds, sortable table, keyset paging, event modal |
| `/compare` | two counties or two categories side by side |
| `/counties/:fips` | county profile — storms and FEMA, reported separately |

## The part that isn't generic

The API returns a `disclosures` object with most responses because several figures mislead
without a caveat (see `../docs/api_design.md` §3–§5). This UI is the other half of that
contract:

- **`DisclosurePanel`** renders those strings on every analytic view.
- **Per-capita renders `Unavailable`, never `0`.** Three different causes — island areas
  never surveyed, counties outside their own lifespan, and years past the last Census
  vintage. A zero would make Guam look like the safest place in America.
- **`EstimatedBadge`** marks any figure whose population was carried forward from 2025.
- **Compare refuses to pretend.** When one side uses a carried-forward denominator the API
  sets `per_capita_comparable: false` and the page says so instead of drawing the bars.
- **Multi-county events show their share.** A `34%` chip on an Explorer row means the event
  spanned three counties; the modal lists all of them and their weights sum to 100%.
- **County detail never sums NOAA and FEMA.** They are separate cards with the reason in
  between.

## Notes

- **Keyset pagination, not page numbers.** The API paginates on `event_id` over 1.8M rows,
  so Explorer keeps a cursor stack to support Back as well as Next.
- **Table sorting is per-page and labelled as such.** Sorting 1.8M rows client-side is not
  possible; silently sorting only the visible 50 while looking global would be a small lie.
- **Recharts is a separate chunk** (`charts-*.js`, ~110 kB gzip). Rankings and Explorer
  don't load it.

## Data sources by page

| page | NOAA | FEMA |
| :-- | :-- | :-- |
| Rankings | ✅ NOAA source | ✅ FEMA source (toggle) |
| Trends, Explorer, Compare | ✅ | — |
| County profile | ✅ storm history | ✅ federal response |

Every damage figure outside the county profile is **NOAA**. The two are never summed —
see [`../docs/api_design.md`](../docs/api_design.md) §5.

## How a request travels

```
Explorer.tsx  →  api/hooks.ts  →  api/client.ts  →  /api/*
                                                      │  Vite proxy (vite.config.ts)
                                                      ▼
                                   FastAPI router  →  Postgres
```

Filters live in the URL (`lib/useUrlState.ts`), so the hook's query key changes, TanStack
Query refetches, and the view is a shareable link. Which tables each endpoint reads is
documented per-router in `backend/app/routers/*.py`.
