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

    @property
    def dsn(self) -> str:
        return (
            f"host={self.db_host} port={self.db_port} dbname={self.db_name} "
            f"user={self.db_user} password={self.db_password} "
            f"connect_timeout={self.connect_timeout}"
        )


settings = Settings()
