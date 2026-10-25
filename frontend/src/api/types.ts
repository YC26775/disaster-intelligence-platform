/**
 * Hand-written types mirroring the FastAPI responses.
 *
 * Hand-written rather than generated on purpose: the API ships a
 * `disclosures` object on most endpoints, and typing those explicitly is
 * what makes it a COMPILE ERROR to render a number without the caveat
 * that qualifies it. A generated client would type them as a loose
 * record and lose that.
 */

/** Every analytic response carries one. See docs/api_design.md §3-§5. */
export interface Disclosures {
  county_scope?: string;
  allocation?: string;
  per_capita?: string;
  fema_money?: string;
  scope?: string;
  no_combined_total?: string;
  per_capita_warning?: string;
  source_boundary?: string;
  count_vs_magnitude?: string;
  pa_coverage?: string;
  excluded_counties_without_population?: number;
}

export interface Coverage {
  events: {
    total: number;
    attributed_to_counties: number;
    excluded_marine: number;
    excluded_unattributed: number;
    county_coverage_pct: number;
  };
  years: { min: number; max: number };
  population_published_through: number;
  notes: Record<string, string>;
}

export interface StateRow { statecode: string; statename: string; counties: number }
export interface CountyRow { fips: string; name: string; state: string; ishistorical: boolean }

export interface RankingRow {
  rank: number;
  fips: string;
  county: string;
  state: string;
  /** null when the metric is undefined for this county (per-capita with no population) */
  value: number | null;
  event_count: number;
  damage_usd: number;
  deaths: number;
  /** null => per-capita is UNDEFINED, never zero */
  population: number | null;
  /** false => the denominator was carried forward, not published */
  population_exact: boolean | null;
  /** Census Gazetteer centroid; null for the 13 island areas */
  lat: number | null;
  lon: number | null;
}

export interface RankingsResponse {
  metric: string;
  filters: Record<string, unknown>;
  results: RankingRow[];
  disclosures: Disclosures;
}

export interface TrendPoint {
  year: number;
  category?: string;
  event_count: number;
  damage_usd: number;
  deaths: number;
  injuries: number;
  population?: number | null;
  population_exact?: boolean | null;
}

export interface TrendsResponse {
  scope: "nation" | "state" | "county";
  filters: Record<string, unknown>;
  series: TrendPoint[];
  disclosures: Disclosures;
}

export interface EventRow {
  event_id: number;
  begin: string | null;
  end: string | null;
  event_type: string;
  category: string;
  property_damage_usd: number | null;
  crop_damage_usd: number | null;
  deaths: number;
  injuries: number;
  fips: string | null;
  county_name: string | null;
  county_state: string | null;
  /** how many counties this event touched in total */
  county_count: number | null;
  /** < 1 means the event was shared across counties -- do not double count */
  allocation: number | null;
  allocation_method: string | null;
  is_marine: boolean;
  narrative: string | null;
}

export interface EventsResponse {
  results: EventRow[];
  sort: { key: string; order: "asc" | "desc"; server_side: boolean };
  paging: {
    limit: number;
    mode: "keyset" | "offset";
    offset: number | null;
    next_cursor: number | null;
    has_more: boolean;
    max_offset: number | null;
  };
  disclosures: Disclosures;
}

export interface EventDetail {
  event_id: number;
  begin: string | null;
  event_type: string;
  category: string;
  property_damage_usd: number | null;
  deaths: number;
  injuries: number;
  source_cz_type: string;
  /** NWS forecast zone key, e.g. "NJ014". Null for county-coded and marine events. */
  source_zone: string | null;
  /** Human name for that zone, e.g. "Eastern Monmouth". */
  source_zone_name: string | null;
  zone_vintage: string | null;
  is_marine: boolean;
  narrative: string | null;
  counties: {
    fips: string; county: string; state: string;
    allocation: number; allocation_method: string; zone_resolution: string | null;
  }[];
  disclosures: Disclosures;
}

export interface CountyProfile {
  county: {
    fips: string; name: string; state: string; state_name: string;
    is_historical: boolean; latitude: number | null; longitude: number | null;
    latest_population: number | null; latest_population_year: number | null;
  };
  storms: {
    event_count: number; property_damage_usd: number; crop_damage_usd: number;
    deaths: number; injuries: number; first_year: number | null; last_year: number | null;
    by_category: {
      category: string; event_count: number; damage_usd: number;
      crop_damage_usd: number; deaths: number; injuries: number;
    }[];
    top_events: {
      event_id: number; date: string | null; event_type: string; category: string;
      property_damage_usd: number | null; allocation: number; deaths: number;
    }[];
  };
  fema: {
    declarations: {
      count: number; individual_assistance: number; public_assistance: number;
      first: string | null; last: string | null;
    };
    obligations: {
      disasters_with_obligations: number;
      federal_share_usd: number | null;
      project_count: number | null;
      last_obligation_date: string | null;
    };
  };
  disclosures: Disclosures;
}

export interface CompareSide {
  label: string; state: string | null;
  event_count: number; damage_usd: number; deaths: number; injuries: number;
  population: number | null; population_exact: boolean | null;
  damage_per_capita: number | null;
  events_per_100k: number | null;
  deaths_per_100k: number | null;
}

export interface CompareResponse {
  mode: "counties" | "categories";
  filters: Record<string, unknown>;
  /** 2-5 sides; `a`/`b` are kept as aliases for the first two */
  sides: CompareSide[];
  a: CompareSide;
  b: CompareSide;
  delta: { damage_usd: number; event_count: number; deaths: number } | null;
  deltas: { label: string; damage_usd: number; event_count: number; deaths: number }[];
  /** false => one side uses a carried-forward denominator */
  per_capita_comparable: boolean;
  disclosures: Disclosures;
}

/** FEMA-sourced ranking row. Separate type from RankingRow on purpose:
 *  the two sources do not cross-reference, and giving them one shared
 *  type would invite treating a FEMA rank as a NOAA rank. */
export interface FemaRankingRow {
  rank: number;
  fips: string;
  county: string;
  state: string;
  value: number | null;
  declarations: number;
  pa_obligated: number;
  /** how many of this county's disasters have project-level dollars */
  disasters_with_dollars: number;
  ia_declared: number;
  first_year: number | null;
  last_year: number | null;
  population: number | null;
  lat: number | null;
  lon: number | null;
}

export interface FemaRankingsResponse {
  source: "FEMA";
  metric: string;
  filters: Record<string, unknown>;
  results: FemaRankingRow[];
  disclosures: Disclosures;
}
