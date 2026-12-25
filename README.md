# mbcache

A cache in front of the [MusicBrainz web service](https://musicbrainz.org/doc/MusicBrainz_API). It answers `/ws/2/...` requests from its own database, and asks musicbrainz.org only for what it does not have yet. A client uses it by changing its base URL.

It asks MusicBrainz for one thing at a time, with at least a second in between, however many clients it has.

## Run it

mbcache needs PostgreSQL 17 or later and creates its own table. It is tested on 17 and 19. `devenv shell` provides Zig 0.17.1 and the other tools.

```sh
export MBCACHE_DATABASE_URL=postgresql://user@127.0.0.1/mbcache
export MBCACHE_CONTACT=you@example.org
zig build run
curl 'http://127.0.0.1:5883/ws/2/artist/8f6bd1e4-fbe1-4f50-aa9b-94c450ec0f11?inc=genres&fmt=json'
```

| Variable | Default | |
|---|---|---|
| `MBCACHE_DATABASE_URL` | required | |
| `MBCACHE_CONTACT` | required | an email address or URL, sent to MusicBrainz in the User-Agent |
| `MBCACHE_LISTEN` | `127.0.0.1:5883` | there is no login, so keep it on a private address |
| `MBCACHE_ENTRY_DAYS` | `30` | how long an answer is fresh |
| `MBCACHE_SEARCH_DAYS` | `7` | the same for searches |
| `MBCACHE_NOT_FOUND_DAYS` | `1` | the same for "not found" |
| `MBCACHE_QUEUE_SIZE` | `100` | how many fetches may wait |
| `MBCACHE_UPSTREAM_URL` | `https://musicbrainz.org` | |

### In a container

```sh
docker build -t mbcache .
docker run -d --restart unless-stopped --env-file .env mbcache
```

The image holds the program and the certificates for HTTPS. It listens on port 5883 of all its addresses, so do not publish that port to the internet. Put it on a private network with its clients instead.

Several copies can share a database. One of them calls MusicBrainz, and the others only serve what is stored.

## What clients see

It serves lookups, searches and browse requests for the entities of MusicBrainz, plus `/ws/2/genre/all`, as JSON. Ask with `fmt=json` or `Accept: application/json`.

| Status | Meaning |
|---|---|
| 200, 404 | what MusicBrainz said |
| 400 | MusicBrainz refused the request, or this cache does not serve it |
| 405 | the method was not GET |
| 503 | not available yet. Try again after `Retry-After` seconds |

- An answer that is not stored can take up to 8 seconds. After that the client gets a 503, but the fetch goes on, so a later request finds the answer.
- An expired answer is served at once and refreshed in the background. While MusicBrainz is down, it stays in use.
- Stored answers are never deleted.

## Use it with femme

```sh
FEMME_MB_PUBLIC_URL=http://127.0.0.1:5883
FEMME_MB_MIN_INTERVAL_MS=0
```

Leave `FEMME_MB_MIRROR_URL` unset. With the cache as its mirror, femme would call MusicBrainz directly after every 503.

## Development

`check` runs the full gate, and `check fast` only checks the format and compiles. To run one test:

```sh
scripts/with-postgres.sh zig build test -Dtest-filter="part of a name"
```

## Data licence

The data comes from [MusicBrainz](https://musicbrainz.org). Its core data is in the public domain under [CC0](https://creativecommons.org/publicdomain/zero/1.0/). Genres and tags are under [CC BY-NC-SA 3.0](https://creativecommons.org/licenses/by-nc-sa/3.0/): credit MusicBrainz, share under the same licence, and do not use them commercially. mbcache is a non-commercial project.
