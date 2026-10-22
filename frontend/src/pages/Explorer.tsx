/**
 * Event Explorer. EPIC 5 AC: filter panel (state->county cascade,
 * category, year range, damage/fatality thresholds) + sortable paginated
 * results table.
 *
 * SORTING IS SERVER-SIDE. It used to be client-side within the loaded
 * page, which looks identical and answers a different question --
 * "costliest of these 50" rather than "costliest overall". The API now
 * sorts the whole filtered set (backed by partial indexes added in
 * migration 010), so clicking Damage really does find the costliest
 * event in the range.
 *
 * PAGINATION FOLLOWS THE SORT. Default order is by event_id and uses
 * KEYSET paging, which costs the same at any depth over 1.8M rows. Any
 * other sort uses OFFSET, capped by the API at 10,000 rows -- 200 pages,
 * past which the answer is a better filter, not another click.
 *
 * FILTERS LIVE IN THE URL. They used to be useState, so opening a county
 * and pressing Back dropped everything the user had set. Now the view is
 * also a shareable link.
 */
import { useState } from "react";
import { Link } from "react-router-dom";
import { useEvent, useEvents } from "../api/hooks";
import { DataState } from "../components/DataState";
import { DisclosurePanel } from "../components/Disclosure";
import {
  CategorySelect, CountySelect, FilterPanel, Label, NumberField, StateSelect, YearRange,
} from "../components/Filters";
import { YEAR_MAX, YEAR_MIN, dateOnly, num, usd } from "../lib/format";
import { useUrlState } from "../lib/useUrlState";
import type { EventRow } from "../api/types";

/** Must match the API's SORTS whitelist in routers/events.py. */
type SortKey = "event_id" | "begin" | "damage" | "deaths";

const DEFAULTS = {
  state: "", fips: "", category: "", from: YEAR_MIN, to: YEAR_MAX,
  minDamage: "", minDeaths: "", marine: false, limit: 50,
  sort: "begin" as SortKey, order: "desc" as "asc" | "desc", page: 0,
};

export function Explorer() {
  const { state: f, set, reset } = useUrlState(DEFAULTS);
  const [openId, setOpenId] = useState<number | null>(null);

  // Keyset only works on the primary key; every other sort pages by
  // offset. Keeping a cursor stack lets Back work in keyset mode.
  const keyset = f.sort === "event_id";
  const [cursors, setCursors] = useState<(number | null)[]>([null]);

  // Any filter or sort change invalidates paging -- page 3 of the old
  // query is a meaningless position in the new one.
  const bind = <T,>(key: keyof typeof DEFAULTS) => (v: T) => {
    setCursors([null]);
    set({ [key]: v, page: 0 } as Partial<typeof DEFAULTS>);
  };

  const q = useEvents({
    state: f.state || undefined, fips: f.fips || undefined, category: f.category || undefined,
    year_from: f.from, year_to: f.to,
    min_damage: f.minDamage ? Number(f.minDamage) : undefined,
    min_deaths: f.minDeaths ? Number(f.minDeaths) : undefined,
    include_marine: f.marine || undefined,
    sort: f.sort, order: f.order,
    cursor: keyset ? cursors[f.page] ?? null : null,
    offset: keyset ? 0 : f.page * f.limit,
    limit: f.limit,
  });
  const detail = useEvent(openId);
  const rows = q.data?.results ?? [];   // already sorted by the server

  const header = (key: SortKey, label: string, cls = "") => (
    <th className={`cursor-pointer select-none px-3 py-2 hover:text-slate-800 ${cls}`}
        onClick={() => { setCursors([null]);
                         set({ sort: key, page: 0,
                               order: f.sort === key && f.order === "desc" ? "asc" : "desc" }); }}>
      {label}{f.sort === key && <span className="ml-1">{f.order === "desc" ? "↓" : "↑"}</span>}
    </th>
  );

  return (
    <div className="grid gap-6 lg:grid-cols-[280px_1fr]">
      <FilterPanel onReset={reset}>
        <StateSelect value={f.state}
                     onChange={(v) => { setCursors([null]); set({ state: v, fips: "", page: 0 }); }} />
        <CountySelect state={f.state} value={f.fips} onChange={bind("fips")} />
        <CategorySelect value={f.category} onChange={bind("category")} />
        <YearRange from={f.from} to={f.to} onFrom={bind("from")} onTo={bind("to")} />
        <NumberField label="Min damage (USD)" value={f.minDamage} onChange={bind("minDamage")} placeholder="e.g. 1000000" />
        <NumberField label="Min deaths" value={f.minDeaths} onChange={bind("minDeaths")} placeholder="e.g. 1" />
        <div>
          <Label>Rows per page</Label>
          <select className="w-full rounded-md border border-slate-300 bg-white px-3 py-2 text-sm"
                  value={f.limit} onChange={(e) => bind("limit")(Number(e.target.value))}>
            {[25, 50, 100, 200].map((n) => <option key={n} value={n}>{n}</option>)}
          </select>
        </div>
        <label className="flex items-start gap-2 pt-1 text-xs text-slate-600">
          <input type="checkbox" className="mt-0.5" checked={f.marine}
                 onChange={(e) => bind("marine")(e.target.checked)} />
          <span>
            Include marine events
            <span className="block text-slate-400">Open-water events have no county.</span>
          </span>
        </label>
      </FilterPanel>

      <section>
        <div className="flex flex-wrap items-baseline justify-between gap-2">
          <div>
            <h1 className="text-lg font-semibold text-slate-900">Event explorer</h1>
            <p className="mt-0.5 text-sm text-slate-500">
              Page {f.page + 1} · sorted by {f.sort.replace(/_/g, " ")} ({f.order})
              <span className="ml-2 rounded bg-slate-100 px-1.5 py-0.5 text-xs">NOAA</span>
            </p>
          </div>
          <p className="text-xs text-slate-400">
            Sorted across all matching events{!keyset && ` · max ${num(q.data?.paging.max_offset ?? 10000)} deep`}
          </p>
        </div>

        <div className="mt-4">
          <DataState
            isLoading={q.isLoading} isFetching={q.isFetching} error={q.error}
            isEmpty={rows.length === 0}
            emptyMessage="No events match these filters"
            emptyHint="Thresholds are the usual cause — try lowering min damage or widening the years.">
            <div className="overflow-x-auto rounded-lg border border-slate-200 bg-white">
              <table className="w-full text-sm">
                <thead className="border-b border-slate-200 bg-slate-50 text-left text-xs uppercase tracking-wide text-slate-500">
                  <tr>
                    {header("begin", "Date")}
                    <th className="px-3 py-2">Type</th>
                    <th className="px-3 py-2 hidden md:table-cell">County</th>
                    {header("damage", "Damage", "text-right")}
                    {header("deaths", "Deaths", "text-right hidden sm:table-cell")}
                    <th className="px-3 py-2 w-10" />
                  </tr>
                </thead>
                <tbody className="divide-y divide-slate-100">
                  {rows.map((e: EventRow) => (
                    <tr key={e.event_id} className="hover:bg-slate-50">
                      <td className="px-3 py-2 tabular-nums text-slate-600">{dateOnly(e.begin)}</td>
                      <td className="px-3 py-2">
                        <span className="font-medium text-slate-900">{e.event_type}</span>
                        <span className="ml-1 text-xs text-slate-400">{e.category}</span>
                      </td>
                      <td className="px-3 py-2 text-slate-600 hidden md:table-cell">
                        {e.fips ? (
                          <Link to={`/counties/${e.fips}`} className="hover:underline">
                            {e.county_name ?? e.fips}
                            {e.county_state && <span className="ml-1 text-slate-400">{e.county_state}</span>}
                            <span className="ml-1 text-xs text-slate-400">{e.fips}</span>
                          </Link>
                        ) : (
                          <span className="text-slate-400" title="Zone event whose counties could not be verified, or a marine event">
                            no county
                          </span>
                        )}
                        {/* allocation < 1 => shared across counties. Say so,
                            so nobody reads the damage as this county's alone. */}
                        {e.allocation !== null && e.allocation < 1 && (
                          <span className="ml-1 rounded bg-sky-100 px-1 text-[10px] text-sky-700"
                                title={`Shared across ${e.county_count ?? Math.round(1 / e.allocation)} counties — this county's share is ${(e.allocation * 100).toFixed(0)}%`}>
                            {(e.allocation * 100).toFixed(0)}%
                          </span>
                        )}
                      </td>
                      <td className="px-3 py-2 text-right tabular-nums">{usd(e.property_damage_usd)}</td>
                      <td className="px-3 py-2 text-right tabular-nums hidden sm:table-cell">{e.deaths || "—"}</td>
                      <td className="px-3 py-2 text-right">
                        <button onClick={() => setOpenId(e.event_id)}
                                className="text-xs text-slate-500 hover:text-slate-900 hover:underline">
                          view
                        </button>
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>

            <div className="mt-3 flex items-center justify-between">
              <button disabled={f.page === 0}
                      onClick={() => set({ page: Math.max(0, f.page - 1) })}
                      className="rounded-md border border-slate-300 bg-white px-3 py-1.5 text-sm disabled:opacity-40">
                ← Previous
              </button>
              <span className="text-xs text-slate-500">
                {rows.length} rows · {keyset ? "keyset" : "offset"} paging
              </span>
              <button
                disabled={!q.data?.paging.has_more}
                onClick={() => {
                  if (keyset) {
                    const next = q.data!.paging.next_cursor;
                    setCursors((c) => [...c.slice(0, f.page + 1), next]);
                  }
                  set({ page: f.page + 1 });
                }}
                className="rounded-md border border-slate-300 bg-white px-3 py-1.5 text-sm disabled:opacity-40">
                Next →
              </button>
            </div>
          </DataState>
          <DisclosurePanel disclosures={q.data?.disclosures} />
        </div>
      </section>

      {openId !== null && (
        <div className="fixed inset-0 z-50 flex items-end justify-center bg-slate-900/40 p-4 sm:items-center"
             onClick={() => setOpenId(null)}>
          <div className="max-h-[80vh] w-full max-w-2xl overflow-auto rounded-lg bg-white p-5 shadow-xl"
               onClick={(e) => e.stopPropagation()}>
            {detail.isLoading && <p className="text-sm text-slate-500">Loading…</p>}
            {detail.data && (
              <>
                <div className="flex items-start justify-between gap-4">
                  <div>
                    <h3 className="text-base font-semibold">{detail.data.event_type}</h3>
                    <p className="text-sm text-slate-500">
                      {dateOnly(detail.data.begin)} · {detail.data.category} · event {detail.data.event_id}
                    </p>
                  </div>
                  <button onClick={() => setOpenId(null)} className="text-slate-400 hover:text-slate-700">✕</button>
                </div>
                <dl className="mt-4 grid grid-cols-3 gap-3 text-sm">
                  <div><dt className="text-xs text-slate-500">Damage</dt>
                       <dd className="font-medium">{usd(detail.data.property_damage_usd)}</dd></div>
                  <div><dt className="text-xs text-slate-500">Deaths</dt>
                       <dd className="font-medium">{num(detail.data.deaths)}</dd></div>
                  <div><dt className="text-xs text-slate-500">Injuries</dt>
                       <dd className="font-medium">{num(detail.data.injuries)}</dd></div>
                </dl>
                <h4 className="mt-5 text-xs font-semibold uppercase tracking-wide text-slate-500">
                  Counties ({detail.data.counties.length})
                </h4>
                {detail.data.counties.length > 1 && (
                  <p className="mt-1 text-xs text-slate-500">
                    This event covered several counties. Each row shows that county's share —
                    the shares sum to 100%, so the damage is split, not duplicated.
                  </p>
                )}
                <ul className="mt-2 divide-y divide-slate-100 rounded border border-slate-200">
                  {detail.data.counties.map((c) => (
                    <li key={c.fips} className="flex items-center justify-between px-3 py-1.5 text-sm">
                      <Link to={`/counties/${c.fips}`} onClick={() => setOpenId(null)}
                            className="hover:underline">{c.county}, {c.state}</Link>
                      <span className="tabular-nums text-slate-500">
                        {(c.allocation * 100).toFixed(1)}%
                        <span className="ml-2 text-xs text-slate-400">{c.zone_resolution ?? c.allocation_method}</span>
                      </span>
                    </li>
                  ))}
                </ul>
                {detail.data.narrative && (
                  <p className="mt-4 whitespace-pre-line text-sm leading-relaxed text-slate-700">
                    {detail.data.narrative}
                  </p>
                )}
              </>
            )}
          </div>
        </div>
      )}
    </div>
  );
}
