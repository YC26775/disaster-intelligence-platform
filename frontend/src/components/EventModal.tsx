/**
 * Event detail modal — shared by the Event Explorer and the county
 * profile's "costliest events" table.
 *
 * Extracted rather than duplicated: the multi-county disclosure
 * ("shares sum to 100%, so the damage is split, not duplicated") is the
 * kind of caveat that silently drifts out of sync when two copies exist.
 * One component means one place to be right.
 */
import { Link } from "react-router-dom";
import { useEvent } from "../api/hooks";
import { Spinner } from "./DataState";
import { dateOnly, num, usd } from "../lib/format";

export function EventModal({ eventId, onClose }: {
  eventId: number | null;
  onClose: () => void;
}) {
  const q = useEvent(eventId);
  if (eventId === null) return null;
  const d = q.data;

  return (
    <div className="fixed inset-0 z-50 flex items-end justify-center bg-slate-900/40 p-4 sm:items-center"
         onClick={onClose} role="dialog" aria-modal="true">
      <div className="max-h-[80vh] w-full max-w-2xl overflow-auto rounded-lg bg-white p-5 shadow-xl"
           onClick={(e) => e.stopPropagation()}>
        {q.isLoading && <Spinner label="Loading event" />}
        {q.error && (
          <p className="text-sm text-red-700">
            Could not load event {eventId}.
            <button onClick={onClose} className="ml-2 underline">Close</button>
          </p>
        )}
        {d && (
          <>
            <div className="flex items-start justify-between gap-4">
              <div>
                <h3 className="text-base font-semibold">{d.event_type}</h3>
                <p className="text-sm text-slate-500">
                  {dateOnly(d.begin)} · {d.category} ·{" "}
                  <span className="font-mono text-xs">event {d.event_id}</span>
                </p>
                {/* THE ZONE NAME IS WHY TWO ROWS CAN LOOK IDENTICAL.
                    Monmouth County NJ is split into Eastern and Western
                    forecast zones, so Hurricane Sandy produced two
                    Coastal Flood events in the same county on the same
                    day, each with its own $5.00B estimate. They are
                    distinct NOAA records, not a duplicate -- and the
                    zone name is the only field that says so. */}
                {d.source_zone_name && (
                  <p className="mt-1 text-sm">
                    <span className="rounded bg-sky-50 px-2 py-0.5 text-sky-900">
                      NWS zone <strong>{d.source_zone_name}</strong>
                      <span className="ml-1 font-mono text-xs text-sky-700">{d.source_zone}</span>
                    </span>
                  </p>
                )}
                {!d.source_zone_name && d.source_cz_type === "C" && (
                  <p className="mt-1 text-xs text-slate-400">
                    County-coded event — NOAA recorded it against a county directly,
                    not a forecast zone.
                  </p>
                )}
              </div>
              <button onClick={onClose} aria-label="Close"
                      className="text-slate-400 hover:text-slate-700">✕</button>
            </div>

            <dl className="mt-4 grid grid-cols-3 gap-3 text-sm">
              <div><dt className="text-xs text-slate-500">Damage</dt>
                   <dd className="font-medium">{usd(d.property_damage_usd)}</dd></div>
              <div><dt className="text-xs text-slate-500">Deaths</dt>
                   <dd className="font-medium">{num(d.deaths)}</dd></div>
              <div><dt className="text-xs text-slate-500">Injuries</dt>
                   <dd className="font-medium">{num(d.injuries)}</dd></div>
            </dl>

            <h4 className="mt-5 text-xs font-semibold uppercase tracking-wide text-slate-500">
              Counties ({d.counties.length})
            </h4>
            {d.counties.length > 1 && (
              <p className="mt-1 text-xs text-slate-500">
                This event covered several counties. Each row shows that county's share —
                the shares sum to 100%, so the damage is split, not duplicated.
              </p>
            )}
            {d.counties.length === 0 && (
              <p className="mt-1 text-xs text-slate-500">
                No county attribution — this is either a marine event or a forecast-zone
                event whose counties could not be verified.
              </p>
            )}
            <ul className="mt-2 divide-y divide-slate-100 rounded border border-slate-200">
              {d.counties.map((c) => (
                <li key={c.fips} className="flex items-center justify-between px-3 py-1.5 text-sm">
                  <Link to={`/counties/${c.fips}`} onClick={onClose} className="hover:underline">
                    {c.county}, {c.state}
                  </Link>
                  <span className="tabular-nums text-slate-500">
                    {(c.allocation * 100).toFixed(1)}%
                    <span className="ml-2 text-xs text-slate-400">
                      {c.zone_resolution ?? c.allocation_method}
                    </span>
                  </span>
                </li>
              ))}
            </ul>

            {d.source_zone_name && (
              <p className="mt-3 rounded-md bg-slate-50 px-3 py-2 text-xs leading-relaxed text-slate-600">
                NOAA records one row per <strong>forecast zone</strong>, and a county can
                contain several. Another event with the same date, type and county is
                therefore a different zone — not a duplicate. Zone boundaries are from the{" "}
                {d.zone_vintage ?? "current"} NWS snapshot.
              </p>
            )}

            {d.narrative && (
              <p className="mt-4 whitespace-pre-line text-sm leading-relaxed text-slate-700">
                {d.narrative}
              </p>
            )}
          </>
        )}
      </div>
    </div>
  );
}
