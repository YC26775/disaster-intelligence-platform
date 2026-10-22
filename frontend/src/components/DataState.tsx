/**
 * The loading / error / empty wrapper.
 *
 * ROADMAP EPIC 5 AC: "no view renders a blank screen on slow network or
 * empty result." Every page routes its query through this component so
 * that rule is structural rather than something each page remembers.
 */
import type { ReactNode } from "react";
import { ApiError } from "../api/client";

interface Props {
  isLoading: boolean;
  isFetching?: boolean;
  error: unknown;
  isEmpty?: boolean;
  emptyMessage?: string;
  emptyHint?: string;
  children: ReactNode;
}

export function Spinner({ label = "Loading" }: { label?: string }) {
  return (
    <div className="flex items-center gap-3 py-12 justify-center text-slate-500" role="status">
      <span className="inline-block h-5 w-5 animate-spin rounded-full border-2 border-slate-300 border-t-slate-600" />
      <span className="text-sm">{label}…</span>
    </div>
  );
}

export function DataState({
  isLoading, isFetching, error, isEmpty, emptyMessage, emptyHint, children,
}: Props) {
  if (isLoading) return <Spinner />;

  if (error) {
    const status = error instanceof ApiError ? error.status : null;
    const msg = error instanceof Error ? error.message : "Unknown error";
    // A 422 is the user's filters, not a broken server -- say so, because
    // "Request failed" sends them to refresh instead of to the filters.
    const isValidation = status === 422;
    return (
      <div className="rounded-lg border border-red-200 bg-red-50 p-6 text-sm" role="alert">
        <p className="font-medium text-red-800">
          {isValidation ? "That filter combination isn't valid" : "Could not load data"}
        </p>
        <p className="mt-1 text-red-700">{msg}</p>
        {!isValidation && (
          <p className="mt-3 text-red-600">
            Is the API running? Start it with{" "}
            <code className="rounded bg-red-100 px-1">uvicorn app.main:app --port 8000</code>{" "}
            from <code className="rounded bg-red-100 px-1">backend/</code>.
          </p>
        )}
      </div>
    );
  }

  if (isEmpty) {
    return (
      <div className="rounded-lg border border-slate-200 bg-white p-10 text-center">
        <p className="text-sm font-medium text-slate-700">{emptyMessage ?? "No results"}</p>
        {emptyHint && <p className="mt-1 text-sm text-slate-500">{emptyHint}</p>}
      </div>
    );
  }

  return (
    <div className={isFetching ? "opacity-60 transition-opacity" : "transition-opacity"}>
      {children}
    </div>
  );
}
