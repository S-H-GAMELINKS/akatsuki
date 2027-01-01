# Akatsuki C++ extension test (integration/cxx-test.sh). Loads gems with C++ extensions, prints the results and exits
FROM docker.io/library/ruby:4.0.10-slim
WORKDIR /app
COPY . .
RUN bundle install
CMD ["bin/check"]
