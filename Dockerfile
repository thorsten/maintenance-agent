# Core image: orchestrator, Claude Code CLI and the common toolchains.
# Add further runtimes (Python, Go, Java, .NET, another PHP version) here.
#
# Base image, Composer, the Rust image and the npm packages are pinned. Renovate raises the pins:
# the images through its Dockerfile support, the *_VERSION arguments through the "renovate:"
# comments above them (preset customManagers:dockerfileVersions in renovate.json).

# Rust comes from the official image, which ships the minimal profile: add what CI jobs commonly
# run. Both directories stay writable for every user, as the official image has them: cargo
# fills its registry cache there, and rustup fetches a toolchain a rust-toolchain.toml pins.
FROM rust:1.100.1-slim-bookworm@sha256:e7e97f5b70b6b2ddad4aa07a235d2cf56863618ea254483aebf9e93fbac6f3bc AS rust
RUN rustup component add clippy rustfmt \
 && chmod -R a+w /usr/local/rustup /usr/local/cargo

FROM node:26.14.0-bookworm-slim@sha256:c54438ba7af5c051f986abcbd084d07111a0c442343f3c27941806a4dddcb57c

# PHP comes from the Sury repository: Debian bookworm itself only ships 8.2.
ARG PHP_VERSION=8.5

# build-essential, pkg-config and libssl-dev are for Rust: the linker and the usual -sys crates.
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      git curl jq ca-certificates unzip make openssh-client \
      build-essential pkg-config libssl-dev \
 && curl -fsSLo /tmp/sury-keyring.deb https://packages.sury.org/debsuryorg-archive-keyring.deb \
 && dpkg -i /tmp/sury-keyring.deb \
 && rm /tmp/sury-keyring.deb \
 && echo "deb [signed-by=/usr/share/keyrings/debsuryorg-archive-keyring.gpg] https://packages.sury.org/php/ bookworm main" \
      > /etc/apt/sources.list.d/php.list \
 && apt-get update \
 && apt-get install -y --no-install-recommends \
      "php${PHP_VERSION}-cli" "php${PHP_VERSION}-xml" "php${PHP_VERSION}-mbstring" \
      "php${PHP_VERSION}-curl" "php${PHP_VERSION}-zip" "php${PHP_VERSION}-intl" \
      "php${PHP_VERSION}-gd" "php${PHP_VERSION}-sqlite3" "php${PHP_VERSION}-bcmath" \
 && rm -rf /var/lib/apt/lists/*

# Debian's composer package would pull in the distribution's PHP again.
COPY --from=composer:2.11.3@sha256:5b2137f112f939a92788ceb5e55f54859d9dbf467a44037cf7760bdda949f365 /usr/bin/composer /usr/local/bin/composer

COPY --from=rust /usr/local/rustup /usr/local/rustup
COPY --from=rust /usr/local/cargo /usr/local/cargo
ENV RUSTUP_HOME=/usr/local/rustup \
    CARGO_HOME=/usr/local/cargo \
    PATH=/usr/local/cargo/bin:$PATH

# Node no longer bundles Corepack (removed in Node 25), so install it from npm.
# renovate: datasource=npm depName=corepack
ARG COREPACK_VERSION=0.36.0
# renovate: datasource=npm depName=@anthropic-ai/claude-code
ARG CLAUDE_CODE_VERSION=2.1.340
RUN npm install -g "corepack@${COREPACK_VERSION}" "@anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}" \
 && corepack enable

# System libraries for headless browsers. End-to-end tests (Playwright and the like) need
# them, and the agent cannot install them at runtime because it is not root. The browsers
# themselves are installed by the project's own tooling. Several browsers are separated by
# spaces, e.g. "chromium firefox webkit".
ARG PLAYWRIGHT_BROWSERS=chromium
# renovate: datasource=npm depName=playwright
ARG PLAYWRIGHT_VERSION=1.65.2
RUN npx --yes "playwright@${PLAYWRIGHT_VERSION}" install-deps ${PLAYWRIGHT_BROWSERS} \
 && rm -rf /var/lib/apt/lists/* /root/.npm

COPY --chown=node:node . /opt/maintenance-agent

# Do not run as root: fewer privileges for the agent.
USER node
WORKDIR /home/node
ENTRYPOINT ["/opt/maintenance-agent/bin/run.sh"]
