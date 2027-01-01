FROM docker.io/library/ruby:4.0.10-slim
WORKDIR /rails
ENV RAILS_ENV="production" \
    BUNDLE_WITHOUT="development" \
    MALLOC_CONF="narenas:2,background_thread:true" \
    LD_PRELOAD="/usr/local/lib/libjemalloc.so"
RUN useradd rails --uid 1000 --create-home --shell /bin/bash
USER 1000:1000
EXPOSE 3000
CMD ["bundle", "exec", "rackup", "-o", "0.0.0.0"]
