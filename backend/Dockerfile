FROM python:3.14-slim AS builder

    RUN apt-get update && \
    apt-get install -y --no-install-recommends build-essential libpq-dev && \
    apt-get clean && \
    rm -rf /var/lib/apt/lists/*
    RUN pip install --no-cache-dir --upgrade pyopenssl

    COPY --from=ghcr.io/astral-sh/uv:latest /uv /uvx /bin/

    WORKDIR /root_project

    # Install dependencies first (cached unless lock/pyproject change)
    COPY uv.lock pyproject.toml ./
    ENV VIRTUAL_ENV=/opt/venv
    ENV UV_PROJECT_ENVIRONMENT=/opt/venv
    RUN uv venv $VIRTUAL_ENV
    ENV PATH="$VIRTUAL_ENV/bin:$PATH"
    RUN uv sync --locked --no-dev --extra otel --no-install-project

    # Copy source and install the project itself (fast, deps already cached)
    COPY . .
    RUN uv sync --locked --no-dev --extra otel --no-editable --compile-bytecode

FROM python:3.14-slim AS runtime

    RUN apt-get update && \
    apt-get install -y --no-install-recommends libpq5 && \
    apt-get clean && \
    rm -rf /var/lib/apt/lists/*

    WORKDIR /root_project

    COPY --from=ghcr.io/astral-sh/uv:latest /uv /uvx /bin/

    COPY --from=builder /opt/venv /opt/venv
    COPY --from=builder /root_project /root_project
    ENV VIRTUAL_ENV=/opt/venv
    ENV PATH="/opt/venv/bin:$PATH"
    ENV UV_PROJECT_ENVIRONMENT=/opt/venv
    ENV UV_NO_SYNC=true

    # Keep the application and virtualenv owned by root in the deployed image.
    RUN groupadd --gid 10001 ow && \
        useradd --uid 10001 --gid ow --create-home --shell /usr/sbin/nologin ow && \
        chmod 0700 /home/ow && \
        install -d -m 0555 /opt/ow-health
    ENV HOME=/home/ow PYTHONDONTWRITEBYTECODE=1

    # Commit SHA for Sentry release tracking. Optional: defaults to empty when
    # not passed (e.g. local builds), in which case the app falls back to the
    # plain package version.
    ARG GIT_SHA=""
    ENV GIT_SHA=$GIT_SHA

    EXPOSE 8000

# Compose watch and editable extension installs need writable project files.
FROM runtime AS development
    RUN chown -R ow:ow /root_project /opt/venv
    USER 10001:10001

FROM runtime AS production
    # Startup runs many short Python processes. Cache imports once, as the
    # image owner, instead of recompiling dependencies in each process.
    RUN python -m compileall -q -j 2 /root_project/app
    USER 10001:10001
