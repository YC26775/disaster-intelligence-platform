/**
 * Formatting helpers.
 *
 * The important one is `perCapita`. docs/api_design.md §4: per-capita is
 * undefined in three structurally different ways, and `null` must NEVER
 * render as 0 -- that would make Guam look like the safest place in
 * America rather than a place with no published population.
 */

export const UNAVAILABLE = "Unavailable";

export function usd(n: number | null | undefined, compact = true): string {
  if (n === null || n === undefined) return "—";
  const abs = Math.abs(n);
  if (!compact) return n.toLocaleString("en-US", { style: "currency", currency: "USD", maximumFractionDigits: 0 });
  // Negatives are REAL: FEMA deobligates funds after audit. Render the
  // sign rather than hiding it -- see api_design.md §5.4.
  const sign = n < 0 ? "-" : "";
  if (abs >= 1e9) return `${sign}$${(abs / 1e9).toFixed(2)}B`;
  if (abs >= 1e6) return `${sign}$${(abs / 1e6).toFixed(1)}M`;
  if (abs >= 1e3) return `${sign}$${(abs / 1e3).toFixed(0)}K`;
  return `${sign}$${abs.toFixed(0)}`;
}

export function num(n: number | null | undefined, digits = 0): string {
  if (n === null || n === undefined) return "—";
  return n.toLocaleString("en-US", { maximumFractionDigits: digits });
}

/**
 * Population-normalised value. null => UNDEFINED, not zero.
 *
 * `unit` matters and was a real bug: this function used to hardcode a
 * "$" prefix, so "Events per 100k" rendered as "$12.40" -- a COUNT
 * displayed as money. Only damage is currency; events and deaths are
 * counts per 100,000 residents.
 */
export function perCapita(
  value: number | null | undefined,
  population: number | null,
  unit: "usd" | "count" = "usd",
): string {
  if (population === null || population === undefined) return UNAVAILABLE;
  if (value === null || value === undefined) return UNAVAILABLE;
  if (unit === "count") {
    // Rates below 1 would round to "0" and read as "never happens".
    return value >= 10 ? value.toFixed(0)
         : value >= 1  ? value.toFixed(1)
         : value.toFixed(2);
  }
  return value >= 100
    ? `$${value.toLocaleString("en-US", { maximumFractionDigits: 0 })}`
    : `$${value.toFixed(2)}`;
}

export function dateOnly(iso: string | null): string {
  return iso ? iso.slice(0, 10) : "—";
}

/**
 * `unit` drives formatting; `hint` is the plain-English explanation of
 * the denominator, because "per 100k" alone does not say 100k of what.
 */
export const METRICS = [
  { key: "damage",      label: "Property damage", perCapita: false, unit: "usd" as const,   hint: "" },
  { key: "crop_damage", label: "Crop damage",     perCapita: false, unit: "usd" as const,   hint: "" },
  { key: "deaths",      label: "Deaths",          perCapita: false, unit: "count" as const, hint: "" },
  { key: "injuries",    label: "Injuries",        perCapita: false, unit: "count" as const, hint: "" },
  { key: "events",      label: "Event count",     perCapita: false, unit: "count" as const, hint: "" },
  { key: "damage_per_capita", label: "Damage per resident", perCapita: true, unit: "usd" as const,
    hint: "Total property damage divided by the county's population — dollars per resident." },
  { key: "events_per_100k", label: "Events per 100,000 residents", perCapita: true, unit: "count" as const,
    hint: "Events divided by population, times 100,000 — a count, not money. Lets a rural county with few people but many storms rank against a city." },
  { key: "deaths_per_100k", label: "Deaths per 100,000 residents", perCapita: true, unit: "count" as const,
    hint: "Deaths divided by population, times 100,000 — a count, not money." },
] as const;

export const metricDef = (key: string) => METRICS.find((m) => m.key === key);
export const isPerCapita = (metric: string) => metricDef(metric)?.perCapita ?? false;

export function metricValue(
  metric: string,
  row: { value: number | null; population: number | null },
): string {
  const def = metricDef(metric);
  if (def?.perCapita) return perCapita(row.value, row.population, def.unit);
  if (row.value === null) return "—";
  return def?.unit === "usd" ? usd(row.value) : num(row.value, 0);
}

export const YEAR_MIN = 1996;
export const YEAR_MAX = 2026;

/**
 * FEMA metrics. Kept in a SEPARATE table from METRICS because the two
 * sources do not cross-reference and have different valid year ranges.
 *
 * All three are offered together deliberately: a declaration is binary,
 * so count measures how OFTEN a county gets federal involvement while
 * dollars measure how MUCH. Los Angeles ranks #1 by count and #5 by
 * dollars; New York County ranks #1,104 by count and #1 by dollars.
 * Either number alone is misleading.
 */
export const FEMA_METRICS = [
  { key: "fema_declarations", label: "Declarations", unit: "count" as const,
    hint: "How many times this county was included in a federal disaster declaration. Binary — it records that aid was authorised, not how much." },
  { key: "fema_pa_obligated", label: "Federal PA obligated", unit: "usd" as const,
    hint: "Public Assistance dollars obligated to this county: public infrastructure, debris removal, emergency work. Not household aid." },
  { key: "fema_avg_pa_per_declaration", label: "Average PA per disaster", unit: "usd" as const,
    hint: "Dollars divided by the disasters that actually have project detail — distinguishes many small declarations from a few catastrophic ones." },
] as const;

export const femaMetricDef = (key: string) => FEMA_METRICS.find((m) => m.key === key);

export function femaMetricValue(metric: string, value: number | null): string {
  if (value === null) return "—";
  return femaMetricDef(metric)?.unit === "usd" ? usd(value) : num(value, 0);
}

/** FEMA declarations begin in 1959; NOAA's standard taxonomy in 1996. */
export const FEMA_YEAR_MIN = 1959;
