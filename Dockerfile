# Keep in sync with .ruby-version.
ARG RUBY_VERSION=3.4.13

# Static ffmpeg, used by Llm::AudioConverter to remux browser audio to Ogg for
# providers that reject WebM (Azure Foundry MAI-Transcribe). One 119 MB binary,
# where Debian's ffmpeg package pulls in ~490 MB (LLVM, Mesa, Perl). Pinned by
# digest; Dependabot bumps it.
FROM docker.io/mwader/static-ffmpeg:9.1-1@sha256:52d9dd0ea1d6521e6205634f27bb187860b1c5a4bb8f7f1279aded27184ae138 AS ffmpeg

FROM docker.io/library/ruby:$RUBY_VERSION-slim AS base

WORKDIR /rails

# Runtime packages
RUN apt-get update -qq && \
    apt-get install --no-install-recommends -y \
    curl libjemalloc2 postgresql-client && \
    rm -rf /var/lib/apt/lists/* /var/cache/apt/archives/*

# Production by default. Build args (docker-compose.yml passes them from .env)
# can override; empty values fall back to the defaults. These are ENV, not just
# ARG, so they hold in the build stage (bundle install skips development and
# test gems) and at runtime (the app boots in production without the
# deployment having to set RAILS_ENV).
ARG RAILS_ENV BUNDLE_DEPLOYMENT BUNDLE_PATH BUNDLE_WITHOUT
ENV RAILS_ENV=${RAILS_ENV:-production} \
    BUNDLE_DEPLOYMENT=${BUNDLE_DEPLOYMENT:-1} \
    BUNDLE_PATH=${BUNDLE_PATH:-/usr/local/bundle} \
    BUNDLE_WITHOUT=${BUNDLE_WITHOUT:-development:test} \
    HTTP_PORT=8080

# Build stage for gems and precompilation
FROM base AS build

RUN apt-get update -qq && \
    apt-get install --no-install-recommends -y \
    build-essential git libpq-dev libyaml-dev pkg-config && \
    rm -rf /var/lib/apt/lists/* /var/cache/apt/archives/*

# Install gems before copying the app, so code changes reuse this layer.
COPY Gemfile Gemfile.lock ./
RUN bundle install --jobs=4 --retry=3 && \
    rm -rf ~/.bundle/ "${BUNDLE_PATH}"/ruby/*/cache "${BUNDLE_PATH}"/ruby/*/bundler/gems/*/.git && \
    bundle exec bootsnap precompile --gemfile

COPY . .

RUN bundle exec bootsnap precompile app/ lib/ && \
    SECRET_KEY_BASE_DUMMY=1 ./bin/rails assets:precompile

# Final image
FROM base

COPY --from=build "${BUNDLE_PATH}" "${BUNDLE_PATH}"
COPY --from=build /rails /rails
# vendor/ffmpeg/ is where the app looks first (see Llm::AudioConverter).
COPY --from=ffmpeg /ffmpeg /rails/vendor/ffmpeg/ffmpeg

# Run as a non-root user. App code stays root-owned (read-only to the app);
# only the directories Rails writes to are handed over.
RUN groupadd --system --gid 1000 rails && \
    useradd rails --uid 1000 --gid 1000 --create-home --shell /bin/bash && \
    chown -R rails:rails db log storage tmp
USER 1000:1000

# Thruster serves on HTTP_PORT (8080: a non-root user cannot bind 80 on
# Kubernetes) and proxies to Puma on 3000.
ENTRYPOINT ["/rails/bin/docker-entrypoint"]
EXPOSE 8080
CMD ["./bin/thrust", "./bin/rails", "server"]
