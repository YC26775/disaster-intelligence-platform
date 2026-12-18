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

# Dependencies first, in their own layer: application code changes on
# every deploy, the dependency set almost never does, so this layer stays
# in the cache and the push after a code change is small.
COPY requirements-lambda.txt ${LAMBDA_TASK_ROOT}/
RUN pip install --no-cache-dir -r ${LAMBDA_TASK_ROOT}/requirements-lambda.txt -t ${LAMBDA_TASK_ROOT}

COPY app/ ${LAMBDA_TASK_ROOT}/app/

# module.submodule.attribute -- the `handler` object in app/lambda_handler.py
CMD ["app.lambda_handler.handler"]
