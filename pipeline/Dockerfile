# =====================================================================
# The batch pipeline, as a container.
#
# It runs db/rebuild.sh -- THE SAME SCRIPT AND THE SAME SQL the laptop
# runs -- with DIP_TARGET=direct so it points at RDS instead of the
# compose container. That is the whole design: the pipeline is not a
# reimplementation of the local build, it IS the local build, so the
# 144 verify assertions keep their meaning in the cloud.
#
# Debian rather than Alpine on purpose. rebuild.sh leans on `LC_ALL=C
# cut` and `tr` to slice Latin-1 Census files byte-wise; GNU coreutils
# is what that behaviour was developed and verified against, and
# busybox's versions are a gratuitous risk for ~40 MB of image size.
# =====================================================================
FROM public.ecr.aws/docker/library/debian:bookworm-slim

ENV DEBIAN_FRONTEND=noninteractive

# The RDS certificate authorities, so the client can verify WHICH
# database it reached and not merely that the link is encrypted. Fetched
# at build time rather than committed: it is 114 public certificates
# that AWS rotates on its own schedule, and a copy in git would be a
# copy that quietly goes stale. ADD takes the URL directly, so no curl
# is needed in the final image.
#
# Used via PGSSLROOTCERT, which the task definition sets alongside
# PGSSLMODE=verify-full. db/rebuild.sh leaves both alone when they are
# already set, so a laptop run against docker-compose is unaffected.
ADD --chmod=0644 https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem /opt/rds-ca.pem

# postgresql-client-16 from PGDG, not Debian's own package, which is 15.
# RDS runs 16.16, and while psql is tolerant across majors, pinning the
# client to the server's major is the difference between "probably fine"
# and "known good" -- cheap insurance for a job whose whole purpose is
# producing numbers someone will trust.
RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates curl gnupg \
    && install -d /usr/share/postgresql-common/pgdg \
    && curl -fsSL https://www.postgresql.org/media/keys/ACCC4CF8.asc \
         -o /usr/share/postgresql-common/pgdg/apt.postgresql.org.asc \
    && echo "deb [signed-by=/usr/share/postgresql-common/pgdg/apt.postgresql.org.asc] \
https://apt.postgresql.org/pub/repos/apt bookworm-pgdg main" \
         > /etc/apt/sources.list.d/pgdg.list \
    && apt-get update && apt-get install -y --no-install-recommends \
        postgresql-client-16 \
        awscli \
        python3-minimal \
        gzip \
        unzip \
        bash \
    && apt-get purge -y curl gnupg && apt-get autoremove -y \
    && rm -rf /var/lib/apt/lists/*

# The SQL is the payload. Copied as a unit so the image and the
# assertions it runs can never drift apart.
WORKDIR /opt/dip
COPY db/ ./db/
COPY pipeline/entrypoint.sh ./entrypoint.sh
COPY pipeline/run.sh ./run.sh
COPY pipeline/swap.sh ./swap.sh
COPY pipeline/promote-instance.sh ./promote-instance.sh
COPY pipeline/provision-build-instance.sh ./provision-build-instance.sh
COPY pipeline/cleanup-build-instance.sh ./cleanup-build-instance.sh
COPY pipeline/xlsx_to_csv.py ./xlsx_to_csv.py
RUN chmod +x ./entrypoint.sh ./run.sh ./swap.sh ./promote-instance.sh \
             ./provision-build-instance.sh ./cleanup-build-instance.sh \
             ./db/rebuild.sh ./xlsx_to_csv.py

# Fail the BUILD if anything run.sh execs is missing, rather than
# discovering it 84 minutes into a rebuild. That is not hypothetical:
# swap.sh was added to the repo and not to this file, and the pipeline
# ran the full load before exiting 127 on the promotion step.
RUN set -eu; for f in ./entrypoint.sh ./run.sh ./swap.sh ./promote-instance.sh \
                      ./provision-build-instance.sh ./cleanup-build-instance.sh \
                      ./xlsx_to_csv.py ./db/rebuild.sh; do \
      test -x "$f" || { echo "missing or not executable: $f" >&2; exit 1; }; \
    done; echo "entrypoint files present and executable" 

ENV DIP_TARGET=direct \
    DATA_DIR=/tmp/datasets

# Dispatches on the first argument; see pipeline/entrypoint.sh for why
# the stage cannot be an EntryPoint override.
ENTRYPOINT ["/opt/dip/entrypoint.sh"]
CMD ["rebuild"]
