"""Runtime configuration, all overridable by environment variable.

Defaults point at the local Docker Postgres from docker-compose.yml so a
fresh clone runs with no configuration at all. Nothing secret has a
default -- DIP_DB_PASSWORD falls back to the compose dev password only
because that database is local, disposable and holds public federal data.
"""
from pydantic_settings import BaseSettings, SettingsConfigDict


class Settings(BaseSettings):
    model_config = SettingsConfigDict(env_prefix="DIP_", env_file=".env", extra="ignore")

    db_host: str = "localhost"
    db_port: int = 5432
    db_name: str = "disaster"
    db_user: str = "postgres"
    # Matches docker-compose.yml's POSTGRES_PASSWORD. Local dev only --
    # the database is disposable and holds public federal data. Override
    # with DIP_DB_PASSWORD (or a .env file) anywhere else.
    db_password: str = "devpass"

    # Pool sizing. Lambda runs one request per container, so max_size is
    # about local/dev concurrency rather than production throughput.
    pool_min: int = 1
    pool_max: int = 10

    # Hard ceiling on any page size. Without it a caller can ask for a
    # million rows and turn a fast endpoint into an outage.
    # 4000 so /rankings can return every county that exists (3,223) in
    # one page. /events keeps its own tighter per-request limit; this is
    # the ceiling, not the default.
    max_page_size: int = 4000

    # Fail fast. The default 30s pool timeout turns "Postgres isn't
    # running" into a 30-second hang per request, which during a test run
    # means minutes of waiting for what is really one clear error.
    connect_timeout: int = 5
    pool_timeout: float = 5.0

    # A ceiling on any single query, enforced by the server.
    #
    # Not about normal operation: the slowest endpoint warm is 0.23s and
    # /rankings?limit=4000 is 0.16s. It is about the pathological case.
    # On 2026-12-18 requests ran into API Gateway's 30s integration
    # timeout, and a request that hangs for 30s also HOLDS A CONNECTION
    # for 30s -- on a database that allows 79 of them. Capping the query
    # frees the connection at 15s instead, so saturation degrades
    # instead of compounding.
    #
    # 15s rather than something tighter because a cold path has been
    # measured at 8s end to end, and nothing is gained by racing it.
    statement_timeout_ms: int = 15000

    # TLS verification.
    #
    # The server already refuses plaintext -- rds.force_ssl is 1 in the
    # parameter group -- so this was never about whether traffic is
    # encrypted. It is about WHICH server it is encrypted to. libpq's
    # default is "prefer": encrypt if offered, then trust whatever
    # certificate arrives, unverified. "require", which the pipeline
    # used, is no better on that point; it promises TLS and still checks
    # nothing.
    #
    # Default stays permissive because the local docker-compose Postgres
    # serves no certificate and a fresh clone must still run with no
    # configuration. Every deployed component sets verify-full instead,
    # and points sslrootcert at the RDS trust bundle baked into its
    # image. The endpoint is deliberately the real RDS hostname and not
    # a CNAME, precisely so the certificate matches -- see the note on
    # aws_ssm_parameter.db_host.
    db_sslmode: str = "prefer"
    db_sslrootcert: str = ""

    @property
    def dsn(self) -> str:
        parts = [
            f"host={self.db_host}",
            f"port={self.db_port}",
            f"dbname={self.db_name}",
            f"user={self.db_user}",
            f"password={self.db_password}",
            f"connect_timeout={self.connect_timeout}",
            f"sslmode={self.db_sslmode}",
            # Quoted: the value contains a space, and libpq's
            # keyword/value parser would otherwise read "statement_timeout"
            # as the next keyword.
            f"options='-c statement_timeout={self.statement_timeout_ms}'",
        ]
        if self.db_sslrootcert:
            parts.append(f"sslrootcert={self.db_sslrootcert}")
        return " ".join(parts)


settings = Settings()
