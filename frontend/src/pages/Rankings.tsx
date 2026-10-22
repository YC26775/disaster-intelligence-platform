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
import { useRankings } from "../api/hooks";
import { CountyMap } from "../components/CountyMap";
import { DataState } from "../components/DataState";
import { DisclosurePanel, EstimatedBadge } from "../components/Disclosure";
import { CategorySelect, FilterPanel, Label, StateSelect, YearRange } from "../components/Filters";
import { useUrlState } from "../lib/useUrlState";
import { METRICS, YEAR_MAX, YEAR_MIN, isPerCapita, metricDef, metricValue, num, usd } from "../lib/format";

// "All" is 4000, above the 3,223 counties that exist. Rendering ~3.2k
// table rows is roughly 150 ms in React and needs no virtualisation --
// the data is already in memory, the server work is unchanged, and
// capping at 100 was an arbitrary limit rather than a real constraint.
const PAGE_SIZES = [10, 25, 50, 100, 250, 1000, 4000];

const DEFAULTS = {
  metric: "damage", state: "", category: "",
  from: YEAR_MIN, to: YEAR_MAX, limit: 25, exact: false, view: "table",
};

export function Rankings() {
  const { state: f, set, reset } = useUrlState(DEFAULTS);
  const [showAllWarned, setShowAllWarned] = useState(false);

  const q = useRankings({
    metric: f.metric, state: f.state || undefined, category: f.category || undefined,
    year_from: f.from, year_to: f.to, limit: f.limit,
    exact_population_only: f.exact || undefined,
  });

  const def = metricDef(f.metric);
  const perCap = isPerCapita(f.metric);
  const rows = q.data?.results ?? [];

  return (
    <div className="grid gap-6 lg:grid-cols-[280px_1fr]">
      <FilterPanel onReset={reset}>
        <div>
          <Label>Metric</Label>
          <select className="w-full rounded-md border border-slate-300 bg-white px-3 py-2 text-sm"
                  value={f.metric} onChange={(e) => set({ metric: e.target.value })}>
            {METRICS.map((m) => <option key={m.key} value={m.key}>{m.label}</option>)}
          </select>
          {def?.hint && <p className="mt-1 text-xs leading-snug text-slate-500">{def.hint}</p>}
        </div>
        <StateSelect value={f.state} onChange={(v) => set({ state: v })} />
        <CategorySelect value={f.category} onChange={(v) => set({ category: v })} />
        <YearRange from={f.from} to={f.to} onFrom={(v) => set({ from: v })} onTo={(v) => set({ to: v })} />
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
              {def?.label}{f.state && `, ${f.state}`}{f.category && `, ${f.category}`} · {f.from}–{f.to}
              <span className="ml-2 rounded bg-slate-100 px-1.5 py-0.5 text-xs">NOAA</span>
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
              <CountyMap rows={rows} metric={f.metric} />
            ) : (
              <div className="overflow-x-auto rounded-lg border border-slate-200 bg-white">
                <table className="w-full text-sm">
                  <thead className="sticky top-0 border-b border-slate-200 bg-slate-50 text-left text-xs uppercase tracking-wide text-slate-500">
                    <tr>
                      <th className="px-3 py-2 w-12">#</th>
                      <th className="px-3 py-2">County</th>
                      <th className="px-3 py-2 text-right">{def?.label}</th>
                      <th className="px-3 py-2 text-right hidden sm:table-cell">Events</th>
                      <th className="px-3 py-2 text-right hidden md:table-cell">Damage</th>
                      <th className="px-3 py-2 text-right hidden lg:table-cell">Population</th>
                    </tr>
                  </thead>
                  <tbody className="divide-y divide-slate-100">
                    {rows.map((r) => (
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
