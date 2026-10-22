/**
 * Renders the API's `disclosures` object.
 *
 * WHY THIS COMPONENT EXISTS. docs/api_design.md §3-§5 list facts that
 * make a figure misleading if the reader does not know them -- county
 * sums are not national totals, 52.9% of FEMA money has no county,
 * per-capita is undefined for island areas, obligations are "as of" not
 * final. The API deliberately ships those strings WITH the numbers so a
 * frontend cannot quietly drop them. This component is the other half of
 * that contract.
 */
import { useState } from "react";
import type { Disclosures } from "../api/types";

const LABELS: Record<string, string> = {
  county_scope: "County coverage",
  allocation: "Multi-county events",
  per_capita: "Per-capita availability",
  fema_money: "FEMA dollar amounts",
  scope: "Scope",
  no_combined_total: "NOAA vs FEMA",
  per_capita_warning: "Per-capita comparability",
};

export function DisclosurePanel({ disclosures }: { disclosures?: Disclosures }) {
  const [open, setOpen] = useState(false);
  if (!disclosures) return null;

  const entries = Object.entries(disclosures).filter(
    ([k, v]) => typeof v === "string" && v.length > 0 && k in LABELS,
  ) as [string, string][];
  const excluded = disclosures.excluded_counties_without_population;
  if (entries.length === 0 && excluded === undefined) return null;

  return (
    <div className="mt-6 rounded-lg border border-amber-200 bg-amber-50">
      <button
        onClick={() => setOpen((o) => !o)}
        className="flex w-full items-center justify-between px-4 py-3 text-left"
        aria-expanded={open}
      >
        <span className="text-sm font-medium text-amber-900">
          How to read these numbers
          {excluded !== undefined && excluded > 0 && (
            <span className="ml-2 rounded bg-amber-200 px-1.5 py-0.5 text-xs font-normal text-amber-900">
              {excluded} counties excluded
            </span>
          )}
        </span>
        <span className="text-amber-700 text-xs">{open ? "Hide" : "Show"}</span>
      </button>
      {open && (
        <dl className="space-y-3 border-t border-amber-200 px-4 py-3">
          {excluded !== undefined && excluded > 0 && (
            <div>
              <dt className="text-xs font-semibold uppercase tracking-wide text-amber-800">
                Counties excluded
              </dt>
              <dd className="mt-0.5 text-sm text-amber-900">
                {excluded} counties have no published population, so a per-capita ranking
                cannot include them. They are omitted rather than shown as zero.
              </dd>
            </div>
          )}
          {entries.map(([k, v]) => (
            <div key={k}>
              <dt className="text-xs font-semibold uppercase tracking-wide text-amber-800">
                {LABELS[k]}
              </dt>
              <dd className="mt-0.5 text-sm text-amber-900">{v}</dd>
            </div>
          ))}
        </dl>
      )}
    </div>
  );
}

/** Marks a figure whose population denominator was carried forward. */
export function EstimatedBadge({ exact }: { exact: boolean | null | undefined }) {
  if (exact !== false) return null;
  return (
    <span
      title="Population carried forward from the last published Census vintage (2025). This denominator is an assumption, not a published figure."
      className="ml-1 cursor-help rounded bg-slate-200 px-1 text-[10px] font-medium text-slate-600 align-middle"
    >
      est
    </span>
  );
}
