/**
 * Leaflet bubble map of ranked counties.
 *
 * WHY BUBBLES AND NOT A CHOROPLETH. A filled-county choropleth needs
 * county polygons -- a 3-10 MB TopoJSON that has to be version-matched
 * to the same FIPS vintage as the database, or shapes and data drift
 * apart (Connecticut's planning regions alone would break it). The
 * database already stores Census Gazetteer CENTROIDS for 3,222 of 3,235
 * counties, so a point map needs no new data file and cannot drift:
 * every dot is positioned by the same row that supplies its value.
 *
 * The 13 counties without a centroid are the island areas. They are
 * counted and reported rather than silently missing -- the same rule
 * the rest of the app follows about absent data.
 *
 * Radius is scaled by SQUARE ROOT of value, because a circle's area
 * grows with the square of its radius: scaling radius linearly would
 * make a county with 4x the damage look 16x worse.
 */
import { MapContainer, TileLayer, CircleMarker, Tooltip, useMap } from "react-leaflet";
import { useNavigate } from "react-router-dom";
import { useEffect } from "react";
import "leaflet/dist/leaflet.css";
import type { FemaRankingRow, RankingRow } from "../api/types";
import { femaMetricDef, femaMetricValue, metricValue, metricDef } from "../lib/format";

type Row = RankingRow | FemaRankingRow;

function FitBounds({ rows }: { rows: Row[] }) {
  const map = useMap();
  useEffect(() => {
    const pts = rows.filter((r) => r.lat !== null && r.lon !== null)
                    .map((r) => [r.lat!, r.lon!] as [number, number]);
    if (pts.length > 0) map.fitBounds(pts, { padding: [30, 30], maxZoom: 8 });
  }, [rows, map]);
  return null;
}

export function CountyMap({ rows, metric, source = "noaa" }: {
  rows: Row[]; metric: string; source?: "noaa" | "fema";
}) {
  const navigate = useNavigate();
  const isFema = source === "fema";
  const def = isFema ? femaMetricDef(metric) : metricDef(metric);
  const fmt = (r: Row) =>
    isFema ? femaMetricValue(metric, r.value) : metricValue(metric, r as RankingRow);
  const plottable = rows.filter((r) => r.lat !== null && r.lon !== null && r.value !== null);
  const missing = rows.length - plottable.length;
  const max = Math.max(...plottable.map((r) => Math.abs(r.value!)), 1);
  const unit = def?.unit ?? "usd";

  return (
    <div className="overflow-hidden rounded-lg border border-slate-200 bg-white">
      <MapContainer center={[39.5, -98.35]} zoom={4} scrollWheelZoom
                    style={{ height: 460, width: "100%" }}>
        <TileLayer
          attribution='&copy; <a href="https://www.openstreetmap.org/copyright">OpenStreetMap</a>'
          url="https://{s}.tile.openstreetmap.org/{z}/{x}/{y}.png"
        />
        <FitBounds rows={plottable} />
        {plottable.map((r) => (
          <CircleMarker
            key={r.fips}
            center={[r.lat!, r.lon!]}
            radius={4 + 22 * Math.sqrt(Math.abs(r.value!) / max)}
            pathOptions={{ color: "#0f172a", weight: 1, fillColor: "#0369a1", fillOpacity: 0.45 }}
            eventHandlers={{ click: () => navigate(`/counties/${r.fips}`) }}
          >
            <Tooltip>
              <span className="font-medium">{r.county}, {r.state}</span>
              <br />
              {def?.label}: {fmt(r)}
              <br />
              <span className="text-slate-500">#{r.rank} · click to open</span>
            </Tooltip>
          </CircleMarker>
        ))}
      </MapContainer>
      <p className="border-t border-slate-200 px-3 py-2 text-xs text-slate-500">
        Circle area is proportional to {def?.label.toLowerCase()}
        {unit === "usd" ? "" : " (a count)"}. Click a county to open its profile.
        {missing > 0 && (
          <> {missing} of {rows.length} not shown — the island-area county-equivalents have
          no Census centroid.</>
        )}
      </p>
    </div>
  );
}
