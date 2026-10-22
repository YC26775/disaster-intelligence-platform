import { NavLink, Outlet } from "react-router-dom";
import { useCoverage } from "../api/hooks";
import { num } from "../lib/format";

const NAV = [
  { to: "/rankings", label: "Rankings" },
  { to: "/trends",   label: "Trends" },
  { to: "/explorer", label: "Event Explorer" },
  { to: "/compare",  label: "Compare" },
  { to: "/analyst",  label: "AI Analyst" },
];

export function Layout() {
  const { data: cov } = useCoverage();
  return (
    <div className="min-h-screen">
      <header className="border-b border-slate-200 bg-white">
        <div className="mx-auto max-w-7xl px-4 py-3">
          <div className="flex flex-wrap items-center justify-between gap-2">
            <NavLink to="/" className="text-base font-semibold text-slate-900">
              Disaster Intelligence Platform
            </NavLink>
            {cov && (
              <p className="text-xs text-slate-500">
                {num(cov.events.total)} events · {cov.years.min}–{cov.years.max} ·{" "}
                {cov.events.county_coverage_pct}% mapped to counties
              </p>
            )}
          </div>
          <nav className="mt-3 flex flex-wrap gap-1 border-t border-slate-100 pt-2">
            {NAV.map((n) => (
              <NavLink key={n.to} to={n.to}
                className={({ isActive }) =>
                  `rounded-md px-3 py-1.5 text-sm transition-colors ${
                    isActive ? "bg-slate-900 text-white"
                             : "text-slate-600 hover:bg-slate-100 hover:text-slate-900"}`}>
                {n.label}
              </NavLink>
            ))}
          </nav>
        </div>
      </header>
      <main className="mx-auto max-w-7xl px-4 py-6"><Outlet /></main>
      <footer className="mx-auto max-w-7xl px-4 pb-10 pt-4 text-xs text-slate-400">
        NOAA Storm Events · FEMA OpenFEMA · US Census PEP. Figures carry their own
        caveats — expand “How to read these numbers” on each view.
      </footer>
    </div>
  );
}
