/**
 * Filter state that lives in the URL query string.
 *
 * WHY. Filters used to live in useState, so navigating to a county and
 * pressing Back dropped every filter the user had set -- they landed on
 * an unfiltered Explorer and had to redo the work. Putting the state in
 * the URL fixes that for free and buys three more things:
 *   * Back/Forward work, because each filter change is a history entry
 *     the browser already knows how to restore;
 *   * a filtered view is a LINK the user can bookmark or send to someone;
 *   * a reload does not reset the page.
 *
 * `replace` is used for edits so that typing in a threshold box does not
 * push fifty history entries the user has to press Back through.
 */
import { useCallback, useMemo } from "react";
import { useSearchParams } from "react-router-dom";

export type UrlValue = string | number | boolean | undefined;

export function useUrlState<T extends Record<string, UrlValue>>(defaults: T) {
  const [params, setParams] = useSearchParams();

  const state = useMemo(() => {
    const out = { ...defaults };
    for (const key of Object.keys(defaults) as (keyof T)[]) {
      const raw = params.get(String(key));
      if (raw === null) continue;
      const d = defaults[key];
      out[key] = (typeof d === "number" ? Number(raw)
                : typeof d === "boolean" ? raw === "true"
                : raw) as T[keyof T];
    }
    return out;
  }, [params, defaults]);

  const set = useCallback(
    (patch: Partial<T>, opts: { replace?: boolean } = { replace: true }) => {
      setParams(
        (prev) => {
          const next = new URLSearchParams(prev);
          for (const [k, v] of Object.entries(patch)) {
            // Only non-default values go in the URL, so a pristine view
            // has a clean address instead of twelve redundant params.
            if (v === undefined || v === "" || v === defaults[k as keyof T]) next.delete(k);
            else next.set(k, String(v));
          }
          return next;
        },
        { replace: opts.replace },
      );
    },
    [setParams, defaults],
  );

  const reset = useCallback(() => setParams(new URLSearchParams(), { replace: true }), [setParams]);

  return { state, set, reset };
}
