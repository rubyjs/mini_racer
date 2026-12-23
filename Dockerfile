ARG RUBY_VERSION=4
FROM ruby:${RUBY_VERSION}

RUN if [ -f /etc/alpine-release ]; then \
      apk add --no-cache build-base clang-dev curl git rustup && rustup-init -y --profile minimal; \
    else \
      apt-get update && apt-get install -y --no-install-recommends libclang-dev rustup && \
      rustup set profile minimal && rustup default stable && rm -rf /var/lib/apt/lists/*; \
    fi
ENV PATH="/root/.cargo/bin:${PATH}"

COPY Gemfile mini_racer.gemspec /code/
COPY lib/mini_racer/version.rb /code/lib/mini_racer/version.rb
WORKDIR /code
RUN bundle install

COPY Rakefile /code/
COPY ext /code/ext/
RUN bundle exec rake compile

COPY . /code/
CMD bundle exec irb -rmini_racer
