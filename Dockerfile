ARG RUBY_VERSION=4
FROM ruby:${RUBY_VERSION} AS ruby_development

RUN test ! -f /etc/alpine-release || apk add --no-cache build-base git

COPY Gemfile mini_racer.gemspec /code/
COPY lib/mini_racer/version.rb /code/lib/mini_racer/version.rb
WORKDIR /code
RUN bundle install

COPY Rakefile v8.lock engines.lock /code/
COPY tools/v8 /code/tools/v8
COPY ext /code/ext/
# Use locked assets by default. For an unpublished build, pass an engine
# directory as a named BuildKit context: --build-context engine=...
FROM scratch AS engine
FROM ruby_development
RUN --mount=type=bind,from=engine,source=/,target=/opt/mini-racer-engine \
    if [ -f /opt/mini-racer-engine/manifest.json ]; then export MINI_RACER_ENGINE_DIR=/opt/mini-racer-engine; fi; \
    bundle exec rake compile

COPY . /code/
CMD bundle exec irb -rmini_racer
