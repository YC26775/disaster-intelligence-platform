# Documentation index

Five documents, each with one job. If you are adding to the docs, put it in the one whose
question it answers — the previous layout drifted because the same material was restated
in three places.

| document | answers | do **not** put here |
| :-- | :-- | :-- |
| **[architecture.md](architecture.md)** | What does the system look like, and why those AWS pieces? | schema details, build order |
| **[database_design.md](database_design.md)** | What is the schema and why does it have that shape? | the investigations that forced it |
| **[data_integration_challenges.md](data_integration_challenges.md)** | What was wrong with the source data, how was it found, what was done? | schema definitions |
| **[api_design.md](api_design.md)** | What rules must a query respect so it doesn't silently return a wrong number? | endpoint-by-endpoint reference (that's `/docs` on the running API) |

## Where to start

- **New to the project** → `architecture.md` for the system shape, then `db/README.md`
  to build the database.
- **Writing a query or an endpoint** → `api_design.md` §1 first. It lists five rules that a
  reasonable-looking query violates *silently*.
- **Wondering why a column is shaped oddly** → `database_design.md` for the decision,
  `data_integration_challenges.md` §10 for the finding behind it.

## Conventions

- One `#` H1 per file; sections are `##`, numbered, and numbering does not restart.
- The **corrections log** (`data_integration_challenges.md` §10) is the single home for the
  numbered findings #1–#33. Other documents reference them by number rather than restating.
- Figures are measured against the loaded database and stated with their units and
  coverage. A number without a denominator is a bug in the document.

## Not in this folder

- `notes/` — personal working notes and the build roadmap, gitignored.
- `db/README.md` — how to rebuild the database.
- `backend/README.md`, `frontend/README.md` — how to run each service.
