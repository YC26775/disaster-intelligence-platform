import { Route, Routes } from "react-router-dom";
import { Layout } from "./components/Layout";
import { Home } from "./pages/Home";
import { Rankings } from "./pages/Rankings";
import { Trends } from "./pages/Trends";
import { Explorer } from "./pages/Explorer";
import { Compare } from "./pages/Compare";
import { CountyDetail } from "./pages/CountyDetail";
import { Analyst } from "./pages/Analyst";

export default function App() {
  return (
    <Routes>
      <Route element={<Layout />}>
        <Route index element={<Home />} />
        <Route path="/rankings" element={<Rankings />} />
        <Route path="/trends" element={<Trends />} />
        <Route path="/explorer" element={<Explorer />} />
        <Route path="/compare" element={<Compare />} />
        <Route path="/counties/:fips" element={<CountyDetail />} />
        <Route path="/analyst" element={<Analyst />} />
        <Route path="*" element={
          <div className="py-16 text-center text-sm text-slate-500">Page not found.</div>
        } />
      </Route>
    </Routes>
  );
}
