/**
 * AI Disaster Analyst -- STUB.
 *
 * ROADMAP EPIC 5 asks for an "AI stub page" in the nav; the feature
 * itself is Phase 5 (EPIC 6) and is deliberately not built. This page
 * says so plainly rather than shipping a text box that silently does
 * nothing, which is the worse failure: a user types a question, presses
 * enter, and cannot tell whether it broke or was never implemented.
 */
import { Link } from "react-router-dom";

export function Analyst() {
  return (
    <div className="mx-auto max-w-2xl py-10 text-center">
      <h1 className="text-lg font-semibold text-slate-900">AI Disaster Analyst</h1>
      <span className="mt-2 inline-block rounded-full bg-slate-200 px-3 py-0.5 text-xs font-medium text-slate-600">
        Planned — Phase 5
      </span>
      <p className="mt-4 text-sm leading-relaxed text-slate-600">
        Natural-language questions over the same data — “which Texas counties had the most
        flood damage per person since 2015?” — translated to SQL, executed read-only, and
        returned with the query shown.
      </p>
      <p className="mt-4 rounded-lg border border-slate-200 bg-white p-4 text-left text-sm text-slate-600">
        <strong className="text-slate-800">Why it is not built yet.</strong> Text-to-SQL is
        only as good as the schema it writes against. This database encodes rules a generated
        query gets wrong silently — read the bridge not <code>storm_event.fips</code>, weight
        by allocation, exclude marine, never divide by a missing population. Those are now
        settled and enforced in the serving layer, which is what makes the feature
        tractable rather than a source of confident wrong answers.
      </p>
      <div className="mt-6 flex justify-center gap-2">
        <Link to="/rankings" className="rounded-md bg-slate-900 px-4 py-2 text-sm text-white">
          Browse rankings
        </Link>
        <Link to="/explorer" className="rounded-md border border-slate-300 bg-white px-4 py-2 text-sm">
          Explore events
        </Link>
      </div>
    </div>
  );
}
