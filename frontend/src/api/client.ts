/**
 * Thin fetch wrapper.
 *
 * Base URL is /api in dev (Vite proxies it to FastAPI, so there is one
 * origin and no CORS), overridable by VITE_API_BASE for a deployed API.
 */
const BASE = import.meta.env.VITE_API_BASE ?? "/api";

export class ApiError extends Error {
  constructor(public status: number, message: string) {
    super(message);
    this.name = "ApiError";
  }
}

type Params = Record<string, string | number | boolean | null | undefined>;

export async function get<T>(path: string, params: Params = {}): Promise<T> {
  const qs = new URLSearchParams();
  for (const [k, v] of Object.entries(params)) {
    // Drop empty filters rather than sending `state=` -- FastAPI would
    // treat the empty string as a value and 422 on validation.
    if (v === null || v === undefined || v === "") continue;
    qs.set(k, String(v));
  }
  // `path` may already carry a query string (repeated params like
  // sides=A&sides=B cannot be expressed in the flat params object).
  const sep = path.includes("?") ? "&" : "?";
  const url = `${BASE}${path}${qs.toString() ? `${sep}${qs}` : ""}`;
  const res = await fetch(url);

  if (!res.ok) {
    // FastAPI puts validation problems in `detail`; surface them rather
    // than a generic "request failed", because a 422 here usually means
    // the user picked an impossible filter combination and can fix it.
    let detail = res.statusText;
    try {
      const body = await res.json();
      if (typeof body?.detail === "string") detail = body.detail;
      else if (Array.isArray(body?.detail)) detail = body.detail.map((d: { msg: string }) => d.msg).join("; ");
    } catch { /* non-JSON error body; keep statusText */ }
    throw new ApiError(res.status, detail);
  }
  return res.json() as Promise<T>;
}
