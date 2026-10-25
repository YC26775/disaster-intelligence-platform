/** Reusable filter controls shared by Explorer, Rankings, Trends, Compare. */
import { useCategories, useCounties, useStates } from "../api/hooks";
import { YEAR_MAX, YEAR_MIN } from "../lib/format";

const field = "w-full rounded-md border border-slate-300 bg-white px-3 py-2 text-sm " +
              "focus:border-slate-500 focus:outline-none focus:ring-1 focus:ring-slate-500";

export function Label({ children }: { children: React.ReactNode }) {
  return <label className="mb-1 block text-xs font-medium text-slate-600">{children}</label>;
}

export function StateSelect({ value, onChange, allLabel = "All states" }: {
  value: string; onChange: (v: string) => void; allLabel?: string;
}) {
  const { data: states, isLoading } = useStates();
  return (
    <div>
      <Label>State</Label>
      <select className={field} value={value} onChange={(e) => onChange(e.target.value)}
              disabled={isLoading}>
        <option value="">{isLoading ? "Loading…" : allLabel}</option>
        {states?.map((s) => (
          <option key={s.statecode} value={s.statecode}>{s.statename}</option>
        ))}
      </select>
    </div>
  );
}

/** The state -> county cascade. Disabled until a state is picked, so the
 *  dropdown never has to hold 3,247 counties. */
export function CountySelect({ state, value, onChange }: {
  state: string; value: string; onChange: (v: string) => void;
}) {
  const { data: counties, isLoading } = useCounties(state || undefined);
  return (
    <div>
      <Label>County</Label>
      <select className={field} value={value} onChange={(e) => onChange(e.target.value)}
              disabled={!state || isLoading}>
        <option value="">
          {!state ? "Pick a state first" : isLoading ? "Loading…" : "All counties"}
        </option>
        {counties?.map((c) => <option key={c.fips} value={c.fips}>{c.name}</option>)}
      </select>
    </div>
  );
}

export function CategorySelect({ value, onChange, allLabel = "All categories" }: {
  value: string; onChange: (v: string) => void; allLabel?: string;
}) {
  const { data: categories, isLoading } = useCategories();
  return (
    <div>
      <Label>Category</Label>
      <select className={field} value={value} onChange={(e) => onChange(e.target.value)}
              disabled={isLoading}>
        <option value="">{isLoading ? "Loading…" : allLabel}</option>
        {categories?.map((c) => <option key={c} value={c}>{c}</option>)}
      </select>
    </div>
  );
}

export function YearRange({ from, to, onFrom, onTo, min = YEAR_MIN }: {
  from: number; to: number; onFrom: (n: number) => void; onTo: (n: number) => void;
  /** FEMA declarations start in 1959; NOAA's standard taxonomy in 1996. */
  min?: number;
}) {
  const years = Array.from({ length: YEAR_MAX - min + 1 }, (_, i) => min + i);
  return (
    <div className="grid grid-cols-2 gap-2">
      <div>
        <Label>From</Label>
        <select className={field} value={from} onChange={(e) => onFrom(Number(e.target.value))}>
          {years.map((y) => <option key={y} value={y}>{y}</option>)}
        </select>
      </div>
      <div>
        <Label>To</Label>
        <select className={field} value={to} onChange={(e) => onTo(Number(e.target.value))}>
          {years.map((y) => <option key={y} value={y}>{y}</option>)}
        </select>
      </div>
    </div>
  );
}

export function NumberField({ label, value, onChange, placeholder }: {
  label: string; value: string; onChange: (v: string) => void; placeholder?: string;
}) {
  return (
    <div>
      <Label>{label}</Label>
      <input type="number" min={0} className={field} value={value} placeholder={placeholder}
             onChange={(e) => onChange(e.target.value)} />
    </div>
  );
}

export function FilterPanel({ children, onReset }: {
  children: React.ReactNode; onReset?: () => void;
}) {
  return (
    <aside className="rounded-lg border border-slate-200 bg-white p-4 lg:sticky lg:top-6">
      <div className="mb-3 flex items-center justify-between">
        <h2 className="text-sm font-semibold text-slate-800">Filters</h2>
        {onReset && (
          <button onClick={onReset} className="text-xs text-slate-500 hover:text-slate-800 hover:underline">
            Reset
          </button>
        )}
      </div>
      <div className="space-y-3">{children}</div>
    </aside>
  );
}
