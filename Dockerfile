FROM elixir:1.18.6-otp-28-alpine AS build
ENV MIX_ENV=prod
WORKDIR /mbcache
RUN mix local.hex --force && mix local.rebar --force
COPY mix.exs mix.lock ./
RUN mix deps.get --check-locked && mix deps.compile
COPY lib lib
COPY rel rel
RUN mix release

# The Alpine of the image above, as the release has its Erlang, which uses the libraries of the system.
FROM alpine:3.25
RUN apk add --no-cache ca-certificates libstdc++ ncurses-libs openssl
COPY --from=build /mbcache/_build/prod/rel/mbcache /mbcache
USER 65534:65534
ENV MBCACHE_LISTEN=0.0.0.0:5883
EXPOSE 5883
ENTRYPOINT ["/mbcache/bin/mbcache", "start"]
