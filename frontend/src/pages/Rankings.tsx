/**
 * County Rankings — table + map.
 *
 * Per-capita handling is the part that matters. api_design.md §4:
 * population is unavailable three different ways, and a null must render
 * as "Unavailable" — never 0, which would rank Guam as the safest place
 * in America. The API excludes those counties and reports how many; this
 * page surfaces that count rather than hiding the omission.
 */
import { useState } from "react";
import { Link } from "react-router-dom";
import { useFemaRankings, useIncidentTypes, useRankings } from "../api/hooks";
import { CountyMap } from "../components/CountyMap";
import { DataState } from "../components/DataState";
import { DisclosurePanel, EstimatedBadge } from "../components/Disclosure";
import { CategorySelect, FilterPanel, Label, StateSelect, YearRange } from "../components/Filters";
import { useUrlState } from "../lib/useUrlState";
import type { FemaRankingRow, RankingRow } from "../api/types";
import {
  FEMA_METRICS, FEMA_YEAR_MIN, METRICS, YEAR_MAX, YEAR_MIN, femaMetricDef,
  femaMetricValue, isPerCapita, metricDef, metricValue, num, usd,
} from "../lib/format";

// "All" is 4000, above the 3,223 counties that exist. Rendering ~3.2k
// table rows is roughly 150 ms in React and needs no virtualisation --
// the data is already in memory, the server work is unchanged, and
// capping at 100 was an arbitrary limit rather than a real constraint.
const PAGE_SIZES = [10, 25, 50, 100, 250, 1000, 4000];

const DEFAULTS = {
  // `src` switches the DATA SOURCE, not just the metric.
  //
  // NOAA and FEMA do not cross-reference -- this database has no
  // event-to-disaster link -- and they cover different periods (NOAA
  // 1996+, FEMA declarations 1959+). One combined dropdown would invite
  // reading a NOAA rank and a FEMA rank as the same measurement. An
  // explicit switch keeps the boundary visible and lets each source
  // carry its own year range.
  src: "noaa",
  metric: "damage", state: "", category: "", incident: "",
  from: YEAR_MIN, to: YEAR_MAX, limit: 25, exact: false, view: "table",
};

export function Rankings() {
  const { state: f, set, reset } = useUrlState(DEFAULTS);
  const [showAllWarned, setShowAllWarned] = useState(false);

  const isFema = f.src === "fema";
  const { data: incidents } = useIncidentTypes();

  const noaaQ = useRankings({
    metric: f.metric, state: f.state || undefined, category: f.category || undefined,
    year_from: f.from, year_to: f.to, limit: f.limit,
    exact_population_only: f.exact || undefined,
  });
  const femaQ = useFemaRankings({
    metric: f.metric, state: f.state || undefined,
    incident_type: f.incident || undefined,
    year_from: f.from, year_to: f.to, limit: f.limit,
  }, isFema);

  const q = isFema ? femaQ : noaaQ;
  const def = isFema ? femaMetricDef(f.metric) : metricDef(f.metric);
  const perCap = !isFema && isPerCapita(f.metric);
  const rows = q.data?.results ?? [];

  /** Switching source resets the metric and year range to that source's own. */
  const switchSource = (src: "noaa" | "fema") =>
    set({ src, metric: src === "fema" ? "fema_declarations" : "damage",
          category: "", incident: "", exact: false,
          from: src === "fema" ? FEMA_YEAR_MIN : YEAR_MIN, to: YEAR_MAX });

  return (
    <div className="grid gap-6 lg:grid-cols-[280px_1fr]">
      <FilterPanel onReset={reset}>
        <div>
          <Label>Data source</Label>
          <div className="grid grid-cols-2 gap-1">
            {([["noaa", "NOAA"], ["fema", "FEMA"]] as const).map(([k, lbl]) => (
              <button key={k} onClick={() => switchSource(k)}
                className={`rounded-md px-2 py-1.5 text-xs transition-colors ${
                  f.src === k ? "bg-slate-900 text-white" : "bg-slate-100 text-slate-600 hover:bg-slate-200"}`}>
                {lbl}
              </button>
            ))}
          </div>
          <p className="mt-1 text-xs leading-snug text-slate-500">
            {isFema
              ? "Federal disaster declarations and Public Assistance dollars, 1959–2026."
              : "Observed storm events and estimated damage, 1996–2026."}
          </p>
        </div>
        <div>
          <Label>Metric</Label>
          <select className="w-full rounded-md border border-slate-300 bg-white px-3 py-2 text-sm"
                  value={f.metric} onChange={(e) => set({ metric: e.target.value })}>
            {(isFema ? FEMA_METRICS : METRICS).map((m) => (
              <option key={m.key} value={m.key}>{m.label}</option>
            ))}
          </select>
          {def?.hint && <p className="mt-1 text-xs leading-snug text-slate-500">{def.hint}</p>}
        </div>
        <StateSelect value={f.state} onChange={(v) => set({ state: v })} />
        {isFema ? (
          <div>
            <Label>Incident type</Label>
            <select className="w-full rounded-md border border-slate-300 bg-white px-3 py-2 text-sm"
                    value={f.incident} onChange={(e) => set({ incident: e.target.value })}>
              <option value="">All incident types</option>
              {incidents?.map((t) => <option key={t} value={t}>{t}</option>)}
            </select>
            <p className="mt-1 text-xs text-slate-400">
              FEMA's own taxonomy — not mapped to NOAA categories, which would be lossy
              in both directions.
            </p>
          </div>
        ) : (
          <CategorySelect value={f.category} onChange={(v) => set({ category: v })} />
        )}
        <YearRange from={f.from} to={f.to} min={isFema ? FEMA_YEAR_MIN : YEAR_MIN}
                   onFrom={(v) => set({ from: v })} onTo={(v) => set({ to: v })} />
        <div>
          <Label>Show top</Label>
          <select className="w-full rounded-md border border-slate-300 bg-white px-3 py-2 text-sm"
                  value={f.limit}
                  onChange={(e) => { const n = Number(e.target.value);
                                     set({ limit: n }); setShowAllWarned(n >= 1000); }}>
            {PAGE_SIZES.map((n) => (
              <option key={n} value={n}>{n >= 4000 ? "All counties" : n}</option>
            ))}
          </select>
          {showAllWarned && (
            <p className="mt-1 text-xs text-slate-500">
              All 3,223 counties load in one request — fine, just a longer page.
            </p>
          )}
        </div>
        {perCap && (
          <label className="flex items-start gap-2 pt-1 text-xs text-slate-600">
            <input type="checkbox" className="mt-0.5" checked={f.exact}
                   onChange={(e) => set({ exact: e.target.checked })} />
            <span>
              Published population only
              <span className="block text-slate-400">
                Excludes years whose denominator was carried forward from 2025.
              </span>
            </span>
          </label>
        )}
      </FilterPanel>

      <section>
        <div className="flex flex-wrap items-start justify-between gap-2">
          <div>
            <h1 className="text-lg font-semibold text-slate-900">County rankings</h1>
            <p className="mt-0.5 text-sm text-slate-500">
              {def?.label}{f.state && `, ${f.state}`}
              {!isFema && f.category && `, ${f.category}`}
              {isFema && f.incident && `, ${f.incident}`} · {f.from}–{f.to}
              <span className={`ml-2 rounded px-1.5 py-0.5 text-xs ${
                isFema ? "bg-emerald-100 text-emerald-800" : "bg-sky-100 text-sky-800"}`}>
                {isFema ? "FEMA" : "NOAA"}
              </span>
            </p>
          </div>
          <div className="flex gap-1">
            {(["table", "map"] as const).map((v) => (
              <button key={v} onClick={() => set({ view: v })}
                className={`rounded-md px-3 py-1.5 text-xs capitalize transition-colors ${
                  f.view === v ? "bg-slate-900 text-white" : "bg-slate-100 text-slate-600 hover:bg-slate-200"}`}>
                {v}
              </button>
            ))}
          </div>
        </div>

        <div className="mt-4">
          <DataState
            isLoading={q.isLoading} isFetching={q.isFetching} error={q.error}
            isEmpty={rows.length === 0}
            emptyMessage="No counties match these filters"
            emptyHint="Try widening the year range or clearing the category.">
            {f.view === "map" ? (
              <CountyMap rows={rows as (RankingRow | FemaRankingRow)[]}
                         metric={f.metric} source={isFema ? "fema" : "noaa"} />
            ) : (
              <div className="overflow-x-auto rounded-lg border border-slate-200 bg-white">
                <table className="w-full text-sm">
                  <thead className="sticky top-0 border-b border-slate-200 bg-slate-50 text-left text-xs uppercase tracking-wide text-slate-500">
                    {isFema ? (
                      <tr>
                        <th className="px-3 py-2 w-12">#</th>
                        <th className="px-3 py-2">County</th>
                        <th className="px-3 py-2 text-right">{def?.label}</th>
                        <th className="px-3 py-2 text-right hidden sm:table-cell">
                          Declarations
                          <span className="block font-normal normal-case text-slate-400">1959+</span>
                        </th>
                        <th className="px-3 py-2 text-right hidden md:table-cell">
                          PA obligated
                          <span className="block font-normal normal-case text-slate-400">1998+</span>
                        </th>
                        {/* Without this column the average looks wrong: LA County
                            shows 88 declarations and $2.26B, so the eye computes
                            $25.7M -- but only 15 of those 88 have project detail,
                            making the real average $150.7M. Showing the denominator
                            makes the arithmetic checkable instead of surprising. */}
                        <th className="px-3 py-2 text-right hidden lg:table-cell">
                          w/ dollars
                          <span className="block font-normal normal-case text-slate-400">denominator</span>
                        </th>
                        <th className="px-3 py-2 text-right hidden lg:table-cell">Avg / disaster</th>
                        <th className="px-3 py-2 text-right hidden xl:table-cell">Period</th>
                      </tr>
                    ) : (
                      <tr>
                        <th className="px-3 py-2 w-12">#</th>
                        <th className="px-3 py-2">County</th>
                        <th className="px-3 py-2 text-right">{def?.label}</th>
                        <th className="px-3 py-2 text-right hidden sm:table-cell">Events</th>
                        <th className="px-3 py-2 text-right hidden md:table-cell">Damage</th>
                        <th className="px-3 py-2 text-right hidden lg:table-cell">Population</th>
                      </tr>
                    )}
                  </thead>
                  <tbody className="divide-y divide-slate-100">
                    {isFema
                      ? (rows as FemaRankingRow[]).map((r) => (
                        <tr key={r.fips} className="hover:bg-slate-50">
                          <td className="px-3 py-2 text-slate-400">{r.rank}</td>
                          <td className="px-3 py-2">
                            <Link to={`/counties/${r.fips}`}
                                  className="font-medium text-slate-900 hover:underline">
                              {r.county}
                            </Link>
                            <span className="ml-1 text-slate-400">{r.state}</span>
                          </td>
                          <td className="px-3 py-2 text-right font-medium tabular-nums">
                            {femaMetricValue(f.metric, r.value)}
                          </td>
                          <td className="px-3 py-2 text-right tabular-nums text-slate-600 hidden sm:table-cell">
                            {num(r.declarations)}
                          </td>
                          <td className="px-3 py-2 text-right tabular-nums text-slate-600 hidden md:table-cell">
                            {r.pa_obligated > 0 ? usd(r.pa_obligated)
                              : <span className="text-slate-400" title="Declared, but no project-level dollars published (PA detail starts in 1998)">—</span>}
                          </td>
                          <td className="px-3 py-2 text-right tabular-nums text-slate-500 hidden lg:table-cell">
                            {r.disasters_with_dollars}
                            <span className="text-slate-400"> / {r.declarations}</span>
                          </td>
                          <td className="px-3 py-2 text-right tabular-nums text-slate-500 hidden lg:table-cell">
                            {r.disasters_with_dollars > 0
                              ? usd(r.pa_obligated / r.disasters_with_dollars) : "—"}
                          </td>
                          <td className="px-3 py-2 text-right tabular-nums text-slate-400 hidden xl:table-cell">
                            {r.first_year}–{r.last_year}
                          </td>
                        </tr>
                      ))
                      : (rows as RankingRow[]).map((r) => (
                        <tr key={r.fips} className="hover:bg-slate-50">
                          <td className="px-3 py-2 text-slate-400">{r.rank}</td>
                          <td className="px-3 py-2">
                            <Link to={`/counties/${r.fips}`}
                                  className="font-medium text-slate-900 hover:underline">
                              {r.county}
                            </Link>
                            <span className="ml-1 text-slate-400">{r.state}</span>
                          </td>
                          <td className="px-3 py-2 text-right font-medium tabular-nums">
                            {metricValue(f.metric, r)}
                            {perCap && <EstimatedBadge exact={r.population_exact} />}
                          </td>
                          <td className="px-3 py-2 text-right tabular-nums text-slate-600 hidden sm:table-cell">
                            {num(r.event_count)}
                          </td>
                          <td className="px-3 py-2 text-right tabular-nums text-slate-600 hidden md:table-cell">
                            {usd(r.damage_usd)}
                          </td>
                          <td className="px-3 py-2 text-right tabular-nums text-slate-500 hidden lg:table-cell">
                            {r.population === null
                              ? <span className="italic text-slate-400">Unavailable</span>
                              : num(r.population)}
                          </td>
                        </tr>
                      ))}
                  </tbody>
                </table>
              </div>
            )}
            <p className="mt-2 text-xs text-slate-400">{rows.length} counties</p>
          </DataState>
          <DisclosurePanel disclosures={q.data?.disclosures} />
        </div>
      </section>
    </div>
  );
}
