/**
 * Trends. EPIC 5 AC: line/area charts for frequency/damage/fatalities
 * over time, with category breakdown.
 *
 * THE SCOPE CONTROL IS NOT COSMETIC. api_design.md §3: nation figures
 * read storm_event directly and INCLUDE marine + unattributed events;
 * state/county figures are the attributed subset. The two legitimately
 * disagree, so the scope is always shown and the API's own explanation
 * of which one you are looking at is rendered below the chart.
 */
import { useState } from "react";
import {
  Area, AreaChart, Bar, BarChart, CartesianGrid, Legend, Line, LineChart,
  ResponsiveContainer, Tooltip, XAxis, YAxis,
} from "recharts";
import { useTrends } from "../api/hooks";
import { DataState } from "../components/DataState";
import { DisclosurePanel } from "../components/Disclosure";
import { CategorySelect, CountySelect, FilterPanel, Label, StateSelect, YearRange } from "../components/Filters";
import { YEAR_MAX, YEAR_MIN, num, usd } from "../lib/format";

const MEASURES = [
  { key: "event_count", label: "Event frequency", fmt: (n: number) => num(n) },
  { key: "damage_usd",  label: "Property damage", fmt: (n: number) => usd(n) },
  { key: "deaths",      label: "Deaths",          fmt: (n: number) => num(n, 1) },
  { key: "injuries",    label: "Injuries",        fmt: (n: number) => num(n, 1) },
] as const;

const PALETTE = ["#0f172a", "#0369a1", "#b45309", "#15803d", "#7e22ce",
                 "#be123c", "#0e7490", "#a16207", "#4338ca", "#9f1239",
                 "#166534", "#92400e", "#1e40af", "#86198f", "#065f46", "#7c2d12"];

export function Trends() {
  const [scope, setScope] = useState<"nation" | "state" | "county">("nation");
  const [state, setState] = useState("");
  const [fips, setFips] = useState("");
  const [category, setCategory] = useState("");
  const [measure, setMeasure] = useState<(typeof MEASURES)[number]["key"]>("damage_usd");
  const [from, setFrom] = useState(YEAR_MIN);
  const [to, setTo] = useState(YEAR_MAX);
  const [byCategory, setByCategory] = useState(false);
  const [chart, setChart] = useState<"line" | "area" | "bar">("area");
  const [logScale, setLogScale] = useState(false);

  // Don't fire an invalid request: scope=state needs a state, county needs a fips.
  const ready = scope === "nation" || (scope === "state" && !!state) || (scope === "county" && !!fips);

  const q = useTrends({
    scope, state: scope === "state" ? state : undefined,
    fips: scope === "county" ? fips : undefined,
    category: category || undefined, year_from: from, year_to: to,
    group_by_category: byCategory,
  });

  const series = q.data?.series ?? [];
  const m = MEASURES.find((x) => x.key === measure)!;

  // Pivot long -> wide when grouping by category, so Recharts can draw
  // one line per category off a single row per year.
  const categories = byCategory
    ? Array.from(new Set(series.map((p) => p.category).filter(Boolean))) as string[]
    : [];
  const chartData = byCategory
    ? Object.values(
        series.reduce<Record<number, Record<string, number>>>((acc, p) => {
          acc[p.year] ??= { year: p.year };
          acc[p.year][p.category!] = Number(p[measure] ?? 0);
          return acc;
        }, {}),
      ).sort((a, b) => a.year - b.year)
    : series.map((p) => ({ year: p.year, [m.label]: Number(p[measure] ?? 0) }));

  const keys = byCategory ? categories : [m.label];
  /**
   * Log scale, and why it needs care.
   *
   * The problem is real: Harris County's 2017 hurricane is $10B while
   * 2013 is $3.9M, so on a linear axis every other year is a flat line.
   * A log axis fixes that — each gridline is 10x the last — but it has
   * two genuine limitations, so it is a TOGGLE rather than the default:
   *
   *   * log(0) is undefined. Years with zero damage cannot be plotted,
   *     so they are clamped to the domain floor and the caption says so.
   *     Silently dropping them would misrepresent the series.
   *   * it flattens real differences. A reader who does not notice the
   *     axis will badly under-read how much worse 2017 was. Linear stays
   *     the default because the spike IS the story most of the time.
   *
   * Disabled for stacked area/breakdown charts: stacking adds values,
   * and adding them on a log axis produces a visually meaningless total.
   */
  const useLog = logScale && chart !== "area" && !byCategory;
  const positives = chartData.flatMap((row) =>
    keys.map((k) => Number((row as Record<string, number>)[k] ?? 0)).filter((v) => v > 0));
  const floor = positives.length ? Math.max(Math.min(...positives) / 2, 1e-6) : 1;
  const zeroYears = chartData.filter((row) =>
    keys.every((k) => !Number((row as Record<string, number>)[k]))).length;

  const yAxisProps = useLog
    ? { tick: { fontSize: 12 }, width: 70, scale: "log" as const,
        domain: [floor, "auto"] as [number, string], allowDataOverflow: true,
        tickFormatter: (v: number) => m.fmt(v) }
    : { tick: { fontSize: 12 }, width: 70, tickFormatter: (v: number) => m.fmt(v) };

  const reset = () => {
    setScope("nation"); setState(""); setFips(""); setCategory("");
    setMeasure("damage_usd"); setFrom(YEAR_MIN); setTo(YEAR_MAX);
    setByCategory(false); setChart("area"); setLogScale(false);
  };

  return (
    <div className="grid gap-6 lg:grid-cols-[280px_1fr]">
      <FilterPanel onReset={reset}>
        <div>
          <Label>Scope</Label>
          <div className="grid grid-cols-3 gap-1">
            {(["nation", "state", "county"] as const).map((s) => (
              <button key={s} onClick={() => setScope(s)}
                className={`rounded-md px-2 py-1.5 text-xs capitalize transition-colors ${
                  scope === s ? "bg-slate-900 text-white" : "bg-slate-100 text-slate-600 hover:bg-slate-200"}`}>
                {s}
              </button>
            ))}
          </div>
        </div>
        {scope !== "nation" && <StateSelect value={state} onChange={(v) => { setState(v); setFips(""); }} />}
        {scope === "county" && <CountySelect state={state} value={fips} onChange={setFips} />}
        <div>
          <Label>Measure</Label>
          <select className="w-full rounded-md border border-slate-300 bg-white px-3 py-2 text-sm"
                  value={measure} onChange={(e) => setMeasure(e.target.value as typeof measure)}>
            {MEASURES.map((x) => <option key={x.key} value={x.key}>{x.label}</option>)}
          </select>
        </div>
        <CategorySelect value={category} onChange={setCategory} />
        <YearRange from={from} to={to} onFrom={setFrom} onTo={setTo} />
        <div>
          <Label>Chart</Label>
          <div className="grid grid-cols-3 gap-1">
            {(["area", "line", "bar"] as const).map((c) => (
              <button key={c} onClick={() => setChart(c)}
                className={`rounded-md px-2 py-1.5 text-xs capitalize transition-colors ${
                  chart === c ? "bg-slate-900 text-white" : "bg-slate-100 text-slate-600 hover:bg-slate-200"}`}>
                {c}
              </button>
            ))}
          </div>
        </div>
        <label className="flex items-center gap-2 pt-1 text-xs text-slate-600">
          <input type="checkbox" checked={byCategory} onChange={(e) => setByCategory(e.target.checked)} />
          Break down by category
        </label>
        <label className="flex items-start gap-2 text-xs text-slate-600">
          <input type="checkbox" className="mt-0.5" checked={logScale}
                 onChange={(e) => setLogScale(e.target.checked)} disabled={chart === "area" || byCategory} />
          <span>
            Logarithmic scale
            <span className="block text-slate-400">
              {byCategory ? "Not available with a stacked breakdown."
               : chart === "area" ? "Switch to line or bar to enable."
               : "Each gridline is 10x the last, so a $3.9M year stays visible next to a $10B one."}
            </span>
          </span>
        </label>
      </FilterPanel>

      <section>
        <h1 className="text-lg font-semibold text-slate-900">Trends over time</h1>
        <p className="mt-0.5 text-sm text-slate-500">
          {m.label} · <span className="capitalize">{scope}</span>
          {scope === "state" && state && ` (${state})`} · {from}–{to}
          <span className="ml-2 rounded bg-slate-100 px-1.5 py-0.5 text-xs">NOAA</span>
        </p>

        <div className="mt-4">
          {!ready ? (
            <div className="rounded-lg border border-slate-200 bg-white p-10 text-center text-sm text-slate-500">
              Choose a {scope === "state" ? "state" : "county"} to see its trend.
            </div>
          ) : (
            <DataState
              isLoading={q.isLoading} isFetching={q.isFetching} error={q.error}
              isEmpty={series.length === 0}
              emptyMessage="No data for this period"
              emptyHint="Try widening the year range or removing the category filter.">
              <div className="rounded-lg border border-slate-200 bg-white p-4">
                <ResponsiveContainer width="100%" height={380}>
                  {chart === "line" ? (
                    <LineChart data={chartData}>
                      <CartesianGrid strokeDasharray="3 3" stroke="#e2e8f0" />
                      <XAxis dataKey="year" tick={{ fontSize: 12 }} />
                      <YAxis {...yAxisProps} />
                      <Tooltip formatter={(v: number) => m.fmt(v)} />
                      {keys.length > 1 && <Legend wrapperStyle={{ fontSize: 12 }} />}
                      {keys.map((k, i) => (
                        <Line key={k} type="monotone" dataKey={k} dot={false}
                              stroke={PALETTE[i % PALETTE.length]} strokeWidth={2} />
                      ))}
                    </LineChart>
                  ) : chart === "bar" ? (
                    <BarChart data={chartData}>
                      <CartesianGrid strokeDasharray="3 3" stroke="#e2e8f0" />
                      <XAxis dataKey="year" tick={{ fontSize: 12 }} />
                      <YAxis {...yAxisProps} />
                      <Tooltip formatter={(v: number) => m.fmt(v)} />
                      {keys.length > 1 && <Legend wrapperStyle={{ fontSize: 12 }} />}
                      {keys.map((k, i) => (
                        <Bar key={k} dataKey={k} stackId="a" fill={PALETTE[i % PALETTE.length]} />
                      ))}
                    </BarChart>
                  ) : (
                    <AreaChart data={chartData}>
                      <CartesianGrid strokeDasharray="3 3" stroke="#e2e8f0" />
                      <XAxis dataKey="year" tick={{ fontSize: 12 }} />
                      <YAxis {...yAxisProps} />
                      <Tooltip formatter={(v: number) => m.fmt(v)} />
                      {keys.length > 1 && <Legend wrapperStyle={{ fontSize: 12 }} />}
                      {keys.map((k, i) => (
                        <Area key={k} type="monotone" dataKey={k} stackId="a"
                              stroke={PALETTE[i % PALETTE.length]}
                              fill={PALETTE[i % PALETTE.length]} fillOpacity={0.25} />
                      ))}
                    </AreaChart>
                  )}
                </ResponsiveContainer>
                {useLog && (
                  <p className="mt-2 border-t border-slate-100 pt-2 text-xs text-slate-500">
                    Logarithmic axis — each gridline is 10× the one below, so small years stay
                    readable next to a catastrophic one. Differences look smaller than they are.
                    {zeroYears > 0 && ` ${zeroYears} year(s) with no recorded ${m.label.toLowerCase()} cannot be plotted on a log axis and sit at the baseline.`}
                  </p>
                )}
              </div>
            </DataState>
          )}
          <DisclosurePanel disclosures={q.data?.disclosures} />
        </div>
      </section>
    </div>
  );
}
