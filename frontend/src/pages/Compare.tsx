/**
 * Comparison of 2–5 counties or 2–5 categories.
 *
 * Three things this page is careful about:
 *
 * 1. MIXED DENOMINATORS. If one side's population was carried forward
 *    and another's is published, per-capita is not like-for-like. The
 *    API sets per_capita_comparable=false and this page says so instead
 *    of drawing the bars as if they were equivalent.
 * 2. SCALE. Damage is in billions while deaths are in tens, so a single
 *    bar chart makes the small series invisible. Each measure gets its
 *    own chart with its own axis rather than one unreadable one.
 * 3. SCOPE THAT ACTUALLY SCOPES. In categories mode the state selector
 *    used to be ignored by the API, so every state showed identical
 *    numbers. It now filters for real.
 */
import { useState } from "react";
import {
  Bar, BarChart, CartesianGrid, Cell, ResponsiveContainer, Tooltip, XAxis, YAxis,
} from "recharts";
import { useCompare } from "../api/hooks";
import { DataState } from "../components/DataState";
import { DisclosurePanel, EstimatedBadge } from "../components/Disclosure";
import { CategorySelect, CountySelect, FilterPanel, Label, StateSelect, YearRange } from "../components/Filters";
import { YEAR_MAX, YEAR_MIN, num, perCapita, usd } from "../lib/format";
import type { CompareSide } from "../api/types";

const MAX_SIDES = 5;
const PALETTE = ["#0f172a", "#0369a1", "#b45309", "#15803d", "#7e22ce"];

/** Each measure is charted separately — see note 2 above. */
const CHARTS = [
  { key: "damage_usd",        label: "Property damage",        fmt: usd },
  { key: "damage_per_capita", label: "Damage per resident",    fmt: usd,                perCapita: true },
  { key: "event_count",       label: "Events",                 fmt: (n: number) => num(n) },
  { key: "deaths",            label: "Deaths",                 fmt: (n: number) => num(n, 1) },
  { key: "injuries",          label: "Injuries",               fmt: (n: number) => num(n, 1) },
] as const;

interface Slot { state: string; value: string }

export function Compare() {
  const [mode, setMode] = useState<"counties" | "categories">("counties");
  const [slots, setSlots] = useState<Slot[]>([
    { state: "TX", value: "" }, { state: "CA", value: "" },
  ]);
  const [scopeState, setScopeState] = useState("");
  const [scopeFips, setScopeFips] = useState("");
  const [category, setCategory] = useState("");
  const [from, setFrom] = useState(YEAR_MIN);
  const [to, setTo] = useState(YEAR_MAX);

  const chosen = slots.map((s) => s.value).filter(Boolean);
  const ready = chosen.length >= 2 && new Set(chosen).size === chosen.length;

  const q = useCompare(
    { mode, sides: chosen,
      fips: mode === "categories" ? scopeFips || undefined : undefined,
      state: mode === "categories" && !scopeFips ? scopeState || undefined : undefined,
      category: mode === "counties" ? category || undefined : undefined,
      year_from: from, year_to: to },
    ready,
  );
  const d = q.data;
  const sides: CompareSide[] = d?.sides ?? [];

  const setSlot = (i: number, patch: Partial<Slot>) =>
    setSlots((s) => s.map((x, j) => (j === i ? { ...x, ...patch } : x)));
  const addSlot = () => setSlots((s) => [...s, { state: "", value: "" }]);
  const removeSlot = (i: number) => setSlots((s) => s.filter((_, j) => j !== i));
  const switchMode = (m: "counties" | "categories") => {
    setMode(m);
    setSlots([{ state: "TX", value: "" }, { state: "CA", value: "" }]);
  };

  return (
    <div className="grid gap-6 lg:grid-cols-[300px_1fr]">
      <FilterPanel onReset={() => { switchMode("counties"); setScopeState(""); setScopeFips("");
                                    setCategory(""); setFrom(YEAR_MIN); setTo(YEAR_MAX); }}>
        <div>
          <Label>Compare</Label>
          <div className="grid grid-cols-2 gap-1">
            {(["counties", "categories"] as const).map((x) => (
              <button key={x} onClick={() => switchMode(x)}
                className={`rounded-md px-2 py-1.5 text-xs capitalize transition-colors ${
                  mode === x ? "bg-slate-900 text-white" : "bg-slate-100 text-slate-600 hover:bg-slate-200"}`}>
                {x}
              </button>
            ))}
          </div>
        </div>

        {slots.map((slot, i) => (
          <div key={i} className="rounded-md bg-slate-50 p-2">
            <div className="mb-2 flex items-center justify-between">
              <p className="text-xs font-semibold text-slate-700">
                <span className="mr-1 inline-block h-2 w-2 rounded-full"
                      style={{ background: PALETTE[i] }} />
                Side {String.fromCharCode(65 + i)}
              </p>
              {slots.length > 2 && (
                <button onClick={() => removeSlot(i)}
                        className="text-xs text-slate-400 hover:text-red-600">remove</button>
              )}
            </div>
            {mode === "counties" ? (
              <>
                <StateSelect value={slot.state}
                             onChange={(v) => setSlot(i, { state: v, value: "" })} />
                <div className="mt-2">
                  <CountySelect state={slot.state} value={slot.value}
                                onChange={(v) => setSlot(i, { value: v })} />
                </div>
              </>
            ) : (
              <CategorySelect value={slot.value} onChange={(v) => setSlot(i, { value: v })}
                              allLabel="Choose…" />
            )}
          </div>
        ))}

        {slots.length < MAX_SIDES && (
          <button onClick={addSlot}
                  className="w-full rounded-md border border-dashed border-slate-300 py-2 text-xs text-slate-500 hover:border-slate-400 hover:text-slate-700">
            + Add side ({slots.length}/{MAX_SIDES})
          </button>
        )}

        {mode === "counties" ? (
          <CategorySelect value={category} onChange={setCategory} />
        ) : (
          <div className="rounded-md bg-slate-50 p-2">
            <p className="mb-2 text-xs font-semibold text-slate-700">Scope (optional)</p>
            <StateSelect value={scopeState} onChange={(v) => { setScopeState(v); setScopeFips(""); }} />
            <div className="mt-2">
              <CountySelect state={scopeState} value={scopeFips} onChange={setScopeFips} />
            </div>
            <p className="mt-1 text-xs text-slate-400">
              Pick a state to compare within it, or narrow further to one county.
            </p>
          </div>
        )}
        <YearRange from={from} to={to} onFrom={setFrom} onTo={setTo} />
      </FilterPanel>

      <section>
        <h1 className="text-lg font-semibold text-slate-900">Side-by-side comparison</h1>
        <p className="mt-0.5 text-sm text-slate-500">
          {from}–{to}
          {mode === "categories" && scopeState && !scopeFips && ` · ${scopeState}`}
          <span className="ml-2 rounded bg-slate-100 px-1.5 py-0.5 text-xs">NOAA</span>
        </p>

        <div className="mt-4">
          {!ready ? (
            <div className="rounded-lg border border-slate-200 bg-white p-10 text-center text-sm text-slate-500">
              Pick at least two distinct {mode === "counties" ? "counties" : "categories"} to compare.
            </div>
          ) : (
            <DataState isLoading={q.isLoading} isFetching={q.isFetching} error={q.error}>
              {d && (
                <>
                  <div className={`grid gap-3 ${sides.length > 3 ? "sm:grid-cols-3" : "sm:grid-cols-2"}`}>
                    {sides.map((side, i) => (
                      <div key={side.label} className="rounded-lg border border-slate-200 bg-white p-4">
                        <h3 className="flex items-center gap-2 text-sm font-semibold text-slate-900">
                          <span className="inline-block h-2 w-2 rounded-full"
                                style={{ background: PALETTE[i] }} />
                          {side.label}
                          {side.state && <span className="text-slate-400">{side.state}</span>}
                        </h3>
                        <dl className="mt-3 space-y-1.5 text-sm">
                          <div className="flex justify-between"><dt className="text-slate-500">Damage</dt>
                            <dd className="font-medium tabular-nums">{usd(side.damage_usd)}</dd></div>
                          <div className="flex justify-between"><dt className="text-slate-500">Events</dt>
                            <dd className="font-medium tabular-nums">{num(side.event_count)}</dd></div>
                          <div className="flex justify-between"><dt className="text-slate-500">Deaths</dt>
                            <dd className="font-medium tabular-nums">{num(side.deaths, 1)}</dd></div>
                          <div className="flex justify-between border-t border-slate-100 pt-1.5">
                            <dt className="text-slate-500">Damage / person</dt>
                            <dd className={`font-medium tabular-nums ${side.population === null ? "italic text-slate-400" : ""}`}>
                              {perCapita(side.damage_per_capita, side.population)}
                              <EstimatedBadge exact={side.population_exact} />
                            </dd></div>
                          <div className="flex justify-between">
                            <dt className="text-slate-500">Events / 100k</dt>
                            <dd className={`font-medium tabular-nums ${side.population === null ? "italic text-slate-400" : ""}`}>
                              {perCapita(side.events_per_100k, side.population, "count")}
                            </dd></div>
                        </dl>
                      </div>
                    ))}
                  </div>

                  {!d.per_capita_comparable && (
                    <div className="mt-3 rounded-md border border-amber-300 bg-amber-50 px-3 py-2 text-xs text-amber-900">
                      <strong>Per-capita figures are not strictly comparable.</strong>{" "}
                      At least one side uses a population carried forward from the last
                      published Census vintage. Narrow the year range to 2025 or earlier
                      for an exact comparison.
                    </div>
                  )}

                  <div className="mt-4 grid gap-4 lg:grid-cols-2">
                    {CHARTS.map((c) => {
                      const data = sides.map((s) => ({
                        label: s.label,
                        value: (s as unknown as Record<string, number | null>)[c.key] ?? 0,
                      }));
                      const allNull = "perCapita" in c && sides.every((s) => s.population === null);
                      return (
                        <div key={c.key} className="rounded-lg border border-slate-200 bg-white p-4">
                          <p className="mb-2 text-xs font-medium text-slate-600">{c.label}</p>
                          {allNull ? (
                            <p className="py-10 text-center text-xs italic text-slate-400">
                              Unavailable — no published population for these areas
                            </p>
                          ) : (
                            <ResponsiveContainer width="100%" height={220}>
                              <BarChart data={data}>
                                <CartesianGrid strokeDasharray="3 3" stroke="#e2e8f0" />
                                <XAxis dataKey="label" tick={{ fontSize: 11 }} />
                                <YAxis tick={{ fontSize: 11 }} width={70}
                                       tickFormatter={(v) => c.fmt(v)} />
                                <Tooltip formatter={(v: number) => c.fmt(v)} />
                                <Bar dataKey="value">
                                  {data.map((_, i) => <Cell key={i} fill={PALETTE[i]} />)}
                                </Bar>
                              </BarChart>
                            </ResponsiveContainer>
                          )}
                        </div>
                      );
                    })}
                  </div>
                </>
              )}
            </DataState>
          )}
          <DisclosurePanel disclosures={d?.disclosures} />
        </div>
      </section>
    </div>
  );
}
