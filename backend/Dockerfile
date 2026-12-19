# Lambda container image for the read API.
#
# WHY A CONTAINER AND NOT A ZIP
# psycopg[binary] ships a compiled libpq wheel that must match the Lambda
# runtime's architecture and glibc. Getting that right in a zip means
# building the layer inside a matching container anyway -- so the
# container IS the artifact, and what is tested locally is byte-identical
# to what runs in AWS.
#
# arm64: ~20% cheaper per GB-second than x86_64, and it is the native
# architecture of the Apple Silicon machine this is built on, so there is
# no emulation in the build either.
FROM public.ecr.aws/lambda/python:3.13-arm64

# The RDS certificate authorities, so the client can verify WHICH
# database it reached and not merely that the link is encrypted. Fetched
# at build time rather than committed: it is 114 public certificates
# that AWS rotates on its own schedule, and a copy in git would be a
# copy that quietly goes stale. ADD takes the URL directly, so no curl
# is needed in the final image.
#
# Used by sslrootcert in backend/app/config.py, which only verifies when
# DIP_DB_SSLMODE asks it to -- so a local run against docker-compose,
# which serves no certificate at all, is unaffected.
ADD --chmod=0644 https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem /opt/rds-ca.pem

# Dependencies first, in their own layer: application code changes on
# every deploy, the dependency set almost never does, so this layer stays
# in the cache and the push after a code change is small.
COPY requirements-lambda.txt ${LAMBDA_TASK_ROOT}/
RUN pip install --no-cache-dir -r ${LAMBDA_TASK_ROOT}/requirements-lambda.txt -t ${LAMBDA_TASK_ROOT}

COPY app/ ${LAMBDA_TASK_ROOT}/app/

# module.submodule.attribute -- the `handler` object in app/lambda_handler.py
CMD ["app.lambda_handler.handler"]
