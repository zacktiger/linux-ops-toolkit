# Runs the checks and tests on a real Ubuntu userland: docker build -t lot . && docker run --rm lot
FROM ubuntu:24.04
RUN apt-get update \
 && apt-get install -y --no-install-recommends procps curl shellcheck ca-certificates \
 && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY . .
RUN chmod +x *.sh tests/*.sh
CMD ["bash", "-c", "shellcheck *.sh tests/*.sh && echo 'shellcheck: clean' && bash tests/run_tests.sh"]
