/** TanStack Query hooks -- one per endpoint. */
import { useQuery, keepPreviousData } from "@tanstack/react-query";
import { get } from "./client";
import type {
  CompareResponse, CountyProfile, CountyRow, Coverage, EventDetail,
  EventsResponse, FemaRankingsResponse, RankingsResponse, StateRow, TrendsResponse,
} from "./types";

/** Reference data changes only when the database is rebuilt. */
const STATIC = { staleTime: Infinity, gcTime: Infinity };

export const useCoverage = () =>
  useQuery({ queryKey: ["coverage"], queryFn: () => get<Coverage>("/meta/coverage"), ...STATIC });

export const useStates = () =>
  useQuery({
    queryKey: ["states"],
    queryFn: () => get<{ states: StateRow[] }>("/meta/states").then((r) => r.states),
    ...STATIC,
  });

export const useCategories = () =>
  useQuery({
    queryKey: ["categories"],
    queryFn: () => get<{ categories: string[] }>("/meta/categories").then((r) => r.categories),
    ...STATIC,
  });

/** The state -> county cascade. Disabled until a state is chosen, so we
 *  never pull all 3,247 counties into a dropdown. */
export const useCounties = (state?: string) =>
  useQuery({
    queryKey: ["counties", state],
    queryFn: () => get<{ counties: CountyRow[] }>("/meta/counties", { state }).then((r) => r.counties),
    enabled: !!state,
    ...STATIC,
  });

export interface RankingParams {
  metric: string; state?: string; category?: string;
  year_from?: number; year_to?: number; limit?: number;
  exact_population_only?: boolean;
}
export const useRankings = (p: RankingParams) =>
  useQuery({
    queryKey: ["rankings", p],
    queryFn: () => get<RankingsResponse>("/rankings", { ...p }),
    // Keep the old table on screen while a new filter loads, so the page
    // does not flash empty on every keystroke.
    placeholderData: keepPreviousData,
  });

export interface FemaRankingParams {
  metric: string; state?: string; incident_type?: string;
  year_from?: number; year_to?: number; limit?: number;
}
export const useFemaRankings = (p: FemaRankingParams, enabled = true) =>
  useQuery({
    queryKey: ["fema-rankings", p],
    queryFn: () => get<FemaRankingsResponse>("/rankings/fema", { ...p }),
    enabled,
    placeholderData: keepPreviousData,
  });

/** FEMA incident types, for the FEMA-source filter. */
export const useIncidentTypes = () =>
  useQuery({
    queryKey: ["incident-types"],
    queryFn: () => get<{ incident_types: string[] }>("/meta/incident-types")
                     .then((r) => r.incident_types),
    ...STATIC,
  });

export interface TrendParams {
  scope: "nation" | "state" | "county";
  state?: string; fips?: string; category?: string;
  year_from?: number; year_to?: number; group_by_category?: boolean;
}
export const useTrends = (p: TrendParams) =>
  useQuery({
    queryKey: ["trends", p],
    queryFn: () => get<TrendsResponse>("/trends", { ...p }),
    placeholderData: keepPreviousData,
  });

export interface EventParams {
  state?: string; fips?: string; category?: string;
  year_from?: number; year_to?: number;
  min_damage?: number; min_deaths?: number;
  include_marine?: boolean;
  cursor?: number | null; offset?: number;
  sort?: string; order?: "asc" | "desc";
  limit?: number;
}
export const useEvents = (p: EventParams) =>
  useQuery({
    queryKey: ["events", p],
    queryFn: () => get<EventsResponse>("/events", { ...p }),
    placeholderData: keepPreviousData,
  });

export const useEvent = (id: number | null) =>
  useQuery({
    queryKey: ["event", id],
    queryFn: () => get<EventDetail>(`/events/${id}`),
    enabled: id !== null,
  });

export const useCounty = (fips?: string) =>
  useQuery({
    queryKey: ["county", fips],
    queryFn: () => get<CountyProfile>(`/counties/${fips}`),
    enabled: !!fips,
  });

export interface CompareParams {
  mode: "counties" | "categories";
  /** 2-5 FIPS codes or category names */
  sides: string[];
  fips?: string; state?: string; category?: string;
  year_from?: number; year_to?: number;
}
export const useCompare = (p: CompareParams, enabled: boolean) =>
  useQuery({
    queryKey: ["compare", p],
    queryFn: () => {
      // `sides` repeats in the query string, so it cannot go through the
      // flat params object -- build it onto the path instead.
      const extra = p.sides.map((s) => `sides=${encodeURIComponent(s)}`).join("&");
      const { sides: _ignored, ...rest } = p;
      return get<CompareResponse>(`/compare?${extra}`, { ...rest });
    },
    enabled,
    placeholderData: keepPreviousData,
  });
