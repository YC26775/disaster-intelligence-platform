/** Landing page: what this is, and what the data does and does not cover. */
import { Link } from "react-router-dom";
import { useCoverage } from "../api/hooks";
import { DataState } from "../components/DataState";
import { num } from "../lib/format";

const CARDS = [
  { to: "/rankings", title: "County rankings",
    body: "Rank counties by damage, deaths or per-capita exposure." },
  { to: "/trends", title: "Trends",
    body: "Frequency, damage and fatalities over 1996–2026, by category." },
  { to: "/explorer", title: "Event explorer",
    body: "Search 1.8M individual storm events with filters and thresholds." },
  { to: "/compare", title: "Compare",
    body: "Two counties or two hazard types, side by side." },
];

export function Home() {
  const q = useCoverage();
  const c = q.data;
  return (
    <div>
      <section className="rounded-lg border border-slate-200 bg-white p-6">
        <h1 className="text-xl font-semibold text-slate-900">
          Thirty years of US disasters, reconciled to the county
        </h1>
        <p className="mt-2 max-w-3xl text-sm leading-relaxed text-slate-600">
          NOAA Storm Events, FEMA disaster declarations and obligations, and US Census
          population — joined on a canonical county FIPS that accounts for codes which
          changed, merged or were retired over three decades. Figures carry their own
          caveats because several of them need one.
        </p>
      </section>

      <div className="mt-4">
        <DataState isLoading={q.isLoading} error={q.error}>
          {c && (
            <div className="grid grid-cols-2 gap-3 sm:grid-cols-4">
              <div className="rounded-lg border border-slate-200 bg-white p-3">
                <p className="text-xs text-slate-500">Storm events</p>
                <p className="mt-0.5 text-lg font-semibold tabular-nums">{num(c.events.total)}</p>
                <p className="text-xs text-slate-400">{c.years.min}–{c.years.max}</p>
              </div>
              <div className="rounded-lg border border-slate-200 bg-white p-3">
                <p className="text-xs text-slate-500">Mapped to a county</p>
                <p className="mt-0.5 text-lg font-semibold tabular-nums">
                  {c.events.county_coverage_pct}%
                </p>
                <p className="text-xs text-slate-400">{num(c.events.attributed_to_counties)} events</p>
              </div>
              <div className="rounded-lg border border-slate-200 bg-white p-3">
                <p className="text-xs text-slate-500">Marine (no county)</p>
                <p className="mt-0.5 text-lg font-semibold tabular-nums">{num(c.events.excluded_marine)}</p>
                <p className="text-xs text-slate-400">open water</p>
              </div>
              <div className="rounded-lg border border-slate-200 bg-white p-3">
                <p className="text-xs text-slate-500">Held back</p>
                <p className="mt-0.5 text-lg font-semibold tabular-nums">
                  {num(c.events.excluded_unattributed)}
                </p>
                <p className="text-xs text-slate-400">zone unverified</p>
              </div>
            </div>
          )}
        </DataState>
      </div>

      <div className="mt-4 grid gap-3 sm:grid-cols-2">
        {CARDS.map((card) => (
          <Link key={card.to} to={card.to}
                className="rounded-lg border border-slate-200 bg-white p-4 transition-colors hover:border-slate-400">
            <h2 className="text-sm font-semibold text-slate-900">{card.title}</h2>
            <p className="mt-1 text-sm text-slate-500">{card.body}</p>
          </Link>
        ))}
      </div>

      {c && (
        <p className="mt-4 rounded-lg border border-amber-200 bg-amber-50 p-4 text-xs leading-relaxed text-amber-900">
          <strong>Reading the coverage numbers.</strong> {c.notes.county_scope}{" "}
          Population is published through {c.population_published_through}; later years reuse
          that denominator and are marked <em>est</em>.
        </p>
      )}
    </div>
  );
}
