/**
 * County profile. Drill-down target from Rankings and Explorer.
 *
 * THE RULE THIS PAGE EXISTS TO HONOUR: api_design.md §5.1 and §5.5 --
 * NOAA damage and FEMA obligations measure different quantities and must
 * NEVER be summed, and a designation (eligibility) is not an obligation
 * (money). They are therefore rendered as two separate cards with the
 * explanation between them, and this page computes no combined total.
 */
import { useState } from "react";
import { Link, useNavigate, useParams } from "react-router-dom";
import {
  Bar, BarChart, CartesianGrid, Cell, ResponsiveContainer, Tooltip, XAxis, YAxis,
} from "recharts";
import { useCounty } from "../api/hooks";
import { DataState } from "../components/DataState";
import { EventModal } from "../components/EventModal";
import { DisclosurePanel } from "../components/Disclosure";
import { dateOnly, num, usd } from "../lib/format";

const PALETTE = ["#0f172a", "#0369a1", "#b45309", "#15803d", "#7e22ce", "#be123c",
                 "#0e7490", "#a16207", "#4338ca", "#9f1239", "#166534", "#92400e"];

function Stat({ label, value, sub }: { label: string; value: string; sub?: string }) {
  return (
    <div className="rounded-lg border border-slate-200 bg-white p-3">
      <p className="text-xs text-slate-500">{label}</p>
      <p className="mt-0.5 text-lg font-semibold tabular-nums text-slate-900">{value}</p>
      {sub && <p className="text-xs text-slate-400">{sub}</p>}
    </div>
  );
}

/** The four measures the breakdown chart can show. */
const BREAKDOWNS = [
  { key: "damage_usd",  label: "Damage",   fmt: usd },
  { key: "event_count", label: "Events",   fmt: (n: number) => num(n) },
  { key: "deaths",      label: "Deaths",   fmt: (n: number) => num(n, 1) },
  { key: "injuries",    label: "Injuries", fmt: (n: number) => num(n, 1) },
] as const;

export function CountyDetail() {
  const { fips } = useParams<{ fips: string }>();
  const navigate = useNavigate();
  const q = useCounty(fips);
  const d = q.data;
  const [breakdown, setBreakdown] = useState<(typeof BREAKDOWNS)[number]["key"]>("damage_usd");
  const [openEvent, setOpenEvent] = useState<number | null>(null);
  const chart = BREAKDOWNS.find((b) => b.key === breakdown)!;

  // Sort once and reuse, so bars, colours and labels all come from the
  // same array. Categories with nothing to show for the CURRENT measure
  // are dropped -- Monmouth has six categories at $0 damage, which took
  // up half the axis and pushed real bars out of the visible area.
  const sortedCats = (d?.storms.by_category ?? [])
    .filter((c) => Number(c[breakdown]) > 0)
    .sort((a, b) => Number(b[breakdown]) - Number(a[breakdown]));

  return (
    <div>
      {/* history.back(), NOT a hardcoded /rankings link. The old version
          always returned to Rankings even when the user arrived from the
          Explorer, and it discarded their filters. Going back one entry
          restores whichever page they came from WITH its query string,
          now that filters live in the URL. The Rankings link stays as a
          fallback for a cold load with no history. */}
      {window.history.length > 1 ? (
        <button onClick={() => navigate(-1)} className="text-sm text-slate-500 hover:underline">
          ← Back
        </button>
      ) : (
        <Link to="/rankings" className="text-sm text-slate-500 hover:underline">← Back to rankings</Link>
      )}

      <div className="mt-3">
        <DataState isLoading={q.isLoading} error={q.error}>
          {d && (
            <>
              <header className="flex flex-wrap items-end justify-between gap-3">
                <div>
                  <h1 className="text-xl font-semibold text-slate-900">
                    {d.county.name}
                    <span className="ml-2 text-base font-normal text-slate-500">{d.county.state_name}</span>
                  </h1>
                  <p className="text-sm text-slate-500">
                    FIPS {d.county.fips}
                    {d.county.is_historical && (
                      <span className="ml-2 rounded bg-amber-100 px-1.5 py-0.5 text-xs text-amber-800">
                        historical code
                      </span>
                    )}
                  </p>
                </div>
                <p className="text-sm text-slate-500">
                  {d.county.latest_population === null ? (
                    <span className="italic text-slate-400">
                      Population unavailable — per-capita undefined
                    </span>
                  ) : (
                    <>Population {num(d.county.latest_population)}{" "}
                      <span className="text-slate-400">({d.county.latest_population_year})</span></>
                  )}
                </p>
              </header>

              {/* ---------------- NOAA ---------------- */}
              <h2 className="mt-6 text-sm font-semibold uppercase tracking-wide text-slate-500">
                Storm history (NOAA)
              </h2>
              <div className="mt-2 grid grid-cols-2 gap-3 sm:grid-cols-4">
                <Stat label="Events" value={num(d.storms.event_count)}
                      sub={d.storms.first_year ? `${d.storms.first_year}–${d.storms.last_year}` : undefined} />
                <Stat label="Property damage" value={usd(d.storms.property_damage_usd)} />
                <Stat label="Deaths" value={num(d.storms.deaths, 1)} />
                <Stat label="Injuries" value={num(d.storms.injuries, 1)} />
              </div>

              {d.storms.by_category.length > 0 && (
                <div className="mt-3 rounded-lg border border-slate-200 bg-white p-4">
                  <div className="mb-3 flex flex-wrap items-center justify-between gap-2">
                    <p className="text-xs font-medium text-slate-600">
                      {chart.label} by category
                    </p>
                    <div className="flex gap-1">
                      {BREAKDOWNS.map((b) => (
                        <button key={b.key} onClick={() => setBreakdown(b.key)}
                          className={`rounded-md px-2 py-1 text-xs transition-colors ${
                            breakdown === b.key ? "bg-slate-900 text-white"
                                               : "bg-slate-100 text-slate-600 hover:bg-slate-200"}`}>
                          {b.label}
                        </button>
                      ))}
                    </div>
                  </div>
                  {/* Height scales with the number of categories.
                      FIXED at 280px, Recharts silently DROPPED y-axis
                      labels that would not fit: Monmouth County NJ has
                      12 categories and showed only 6 names, including no
                      label on its largest bar (Flood, $10.0B). interval={0}
                      forces every tick to render; the dynamic height
                      gives them room so they do not overlap instead. */}
                  <ResponsiveContainer width="100%" height={Math.max(220, sortedCats.length * 30)}>
                    <BarChart data={sortedCats} layout="vertical" margin={{ left: 20, right: 16 }}>
                      <CartesianGrid strokeDasharray="3 3" stroke="#e2e8f0" />
                      <XAxis type="number" tick={{ fontSize: 11 }} tickFormatter={(v) => chart.fmt(v)} />
                      <YAxis type="category" dataKey="category" width={120}
                             tick={{ fontSize: 11 }} interval={0} />
                      <Tooltip formatter={(v: number) => chart.fmt(v)} />
                      {/* Cells iterate the SORTED array. Iterating the
                          unsorted one coloured bars by their original
                          position, so colours did not track the bars. */}
                      <Bar dataKey={breakdown}>
                        {sortedCats.map((_, i) => (
                          <Cell key={i} fill={PALETTE[i % PALETTE.length]} />
                        ))}
                      </Bar>
                    </BarChart>
                  </ResponsiveContainer>
                  {/* Deaths and injuries are fractional because a zone
                      event's casualties are shared across the counties
                      its forecast zone covered. */}
                  {(breakdown === "deaths" || breakdown === "injuries") && (
                    <p className="mt-2 border-t border-slate-100 pt-2 text-xs text-slate-500">
                      Fractional values are expected: a multi-county zone event's casualties are
                      split across the counties it covered rather than counted in each.
                    </p>
                  )}
                </div>
              )}

              {d.storms.top_events.length > 0 && (
                <div className="mt-3 overflow-x-auto rounded-lg border border-slate-200 bg-white">
                  <table className="w-full text-sm">
                    <thead className="border-b border-slate-200 bg-slate-50 text-left text-xs uppercase tracking-wide text-slate-500">
                      <tr>
                        <th className="px-3 py-2">Costliest events</th>
                        <th className="px-3 py-2 hidden sm:table-cell">Event ID</th>
                        <th className="px-3 py-2">Date</th>
                        <th className="px-3 py-2 text-right">Damage</th>
                        <th className="px-3 py-2 text-right hidden md:table-cell">Share</th>
                        <th className="px-3 py-2 w-10" />
                      </tr>
                    </thead>
                    <tbody className="divide-y divide-slate-100">
                      {d.storms.top_events.map((e) => (
                        <tr key={e.event_id} className="cursor-pointer hover:bg-slate-50"
                            onClick={() => setOpenEvent(e.event_id)}>
                          <td className="px-3 py-2 font-medium text-slate-800">{e.event_type}</td>
                          <td className="px-3 py-2 hidden sm:table-cell">
                            <button onClick={(ev) => { ev.stopPropagation(); setOpenEvent(e.event_id); }}
                                    className="font-mono text-xs text-slate-500 hover:text-slate-900 hover:underline">
                              {e.event_id}
                            </button>
                          </td>
                          <td className="px-3 py-2 tabular-nums text-slate-600">{dateOnly(e.date)}</td>
                          <td className="px-3 py-2 text-right tabular-nums">{usd(e.property_damage_usd)}</td>
                          <td className="px-3 py-2 text-right tabular-nums text-slate-500 hidden md:table-cell">
                            {/* share < 100% means the event spanned several
                                counties and this is only this county's slice */}
                            {(e.allocation * 100).toFixed(0)}%
                          </td>
                          <td className="px-3 py-2 text-right">
                            <span className="text-xs text-slate-400">view</span>
                          </td>
                        </tr>
                      ))}
                    </tbody>
                  </table>
                </div>
              )}

              {/* ---------------- FEMA ---------------- */}
              <h2 className="mt-8 text-sm font-semibold uppercase tracking-wide text-slate-500">
                Federal response (FEMA)
              </h2>
              <p className="mt-1 max-w-3xl text-xs text-slate-500">
                Shown separately from the storm figures above, and deliberately not added to
                them. NOAA measures total economic loss to everyone; FEMA measures the
                federal share of eligible costs and excludes insured losses. The{" "}
                <em>gap</em> between the two is meaningful — their sum is not.
              </p>
              <div className="mt-2 grid grid-cols-2 gap-3 sm:grid-cols-4">
                <Stat label="Declarations" value={num(d.fema.declarations.count)}
                      sub={d.fema.declarations.first
                        ? `${dateOnly(d.fema.declarations.first)} → ${dateOnly(d.fema.declarations.last)}`
                        : "never declared"} />
                <Stat label="Individual Assistance" value={num(d.fema.declarations.individual_assistance)}
                      sub="declarations" />
                <Stat label="Public Assistance" value={num(d.fema.declarations.public_assistance)}
                      sub="declarations" />
                <Stat
                  label="Federal obligations"
                  value={d.fema.obligations.federal_share_usd === null
                    ? "—" : usd(d.fema.obligations.federal_share_usd)}
                  sub={d.fema.obligations.last_obligation_date
                    ? `obligated as of ${dateOnly(d.fema.obligations.last_obligation_date)}`
                    : "no project-level detail"} />
              </div>

              <DisclosurePanel disclosures={d.disclosures} />
            </>
          )}
        </DataState>
      </div>

      <EventModal eventId={openEvent} onClose={() => setOpenEvent(null)} />
    </div>
  );
}
