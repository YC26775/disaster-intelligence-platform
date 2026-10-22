import { StrictMode } from "react";
import { createRoot } from "react-dom/client";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { BrowserRouter } from "react-router-dom";
import App from "./App";
import "./index.css";

const queryClient = new QueryClient({
  defaultOptions: {
    queries: {
      // The data only changes when the ETL runs, so aggressive refetching
      // is pure waste here.
      staleTime: 5 * 60 * 1000,
      refetchOnWindowFocus: false,
      // A 422 means the filters are wrong; retrying cannot fix it and
      // just delays the error message the user needs to see.
      retry: (count, err) =>
        err instanceof Error && "status" in err && (err as { status: number }).status === 422
          ? false : count < 2,
    },
  },
});

createRoot(document.getElementById("root")!).render(
  <StrictMode>
    <QueryClientProvider client={queryClient}>
      <BrowserRouter><App /></BrowserRouter>
    </QueryClientProvider>
  </StrictMode>,
);
