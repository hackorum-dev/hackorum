# syntax=docker/dockerfile:1

ARG RUBY_VERSION=3.4
FROM ruby:${RUBY_VERSION} AS base

ENV BUNDLE_WITHOUT="development:test" \
    RAILS_ENV=production \
    NODE_ENV=production \
    NPM_CONFIG_PRODUCTION=false

RUN apt-get update -qq && \
    apt-get install -y --no-install-recommends build-essential libpq-dev git curl nodejs npm && \
    rm -rf /var/lib/apt/lists/*

WORKDIR /app

COPY Gemfile Gemfile.lock ./
RUN BUNDLER_VERSION="$(awk '/^BUNDLED WITH/{getline; gsub(/^ +/, ""); print}' Gemfile.lock)" && \
    gem install bundler -v "$BUNDLER_VERSION" && \
    bundle install --jobs=4 --retry=3

COPY . .

# Install JS deps including devDependencies for the PostCSS build, then build CSS.
RUN npm ci --production=false && \
    npm run build:css
RUN SECRET_KEY_BASE=dummy bundle exec rails assets:precompile

FROM ruby:${RUBY_VERSION}-slim AS final

ENV BUNDLE_WITHOUT="development:test" \
    RAILS_ENV=production \
    RAILS_LOG_TO_STDOUT=1 \
    RAILS_SERVE_STATIC_FILES=1 \
    NODE_ENV=production

RUN apt-get update -qq && \
    apt-get install -y --no-install-recommends libpq5 curl git openssh-client bzip2 && \
    rm -rf /var/lib/apt/lists/*

WORKDIR /app

COPY --from=base /usr/local/bundle /usr/local/bundle
COPY --from=base /app /app

# same uid as hackorum_app_uid in infra/ansible. No home and no writable gems: bundler reads its config there
RUN groupadd -g 1600 hackorum && useradd -u 1600 -g 1600 -M -d /nonexistent -s /usr/sbin/nologin hackorum && \
    mkdir -p log storage tmp && chown -R hackorum:hackorum log storage tmp && \
    find /usr/local/bundle -perm -o+w ! -type l -exec chmod o-w {} +
USER hackorum

EXPOSE 3000
CMD ["bundle", "exec", "puma", "-C", "config/puma.rb"]
