# curl, git and python3 are scripts/upstream-check.sh's, git and openssl RepositoryTests'.
FROM swift:6.4.3-trixie
RUN apt-get update -q && apt-get install -qy --no-install-recommends ca-certificates curl git openssl python3 \
    && rm -rf /var/lib/apt/lists/*
