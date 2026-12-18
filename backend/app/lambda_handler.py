"""AWS Lambda entry point.

Mangum translates an API Gateway event into an ASGI scope and the ASGI
response back into an API Gateway response. The FastAPI app itself is
untouched -- `main.app` is the same object uvicorn serves locally, so
there is one application and no second code path to keep in step.

WHY `lifespan="off"`
--------------------
Mangum runs an ASGI lifespan as a context manager AROUND the invocation,
so with it enabled the connection pool would be opened and torn down on
every single request -- a new TCP handshake and a new TLS negotiation per
call, which is most of the latency budget for a query that takes 30ms.

Instead the pool is opened HERE, at module scope. Module import happens
once per execution environment, during Lambda's init phase (which gets
full CPU and is not billed at the per-request rate), and the pool then
survives for the life of the warm container. `db.open_pool()` is
idempotent, so this does not conflict with the lifespan handler that
uvicorn still runs locally.
"""
from mangum import Mangum

from . import db
from .main import app

db.open_pool()

handler = Mangum(app, lifespan="off")
