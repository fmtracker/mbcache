defmodule Mbcache.CacheTest do
  # The real service on a real socket and database, in front of a fake MusicBrainz.
  use ExUnit.Case
  import Mbcache.Harness

  @moduletag :capture_log

  @portishead "/ws/2/artist/8f6bd1e4-fbe1-4f50-aa9b-94c450ec0f11?inc=genres&fmt=json"
  @roads "/ws/2/recording/8a49dba0-253a-4535-b87f-78bb035336ce?inc=artist-credits+releases+release-groups+genres&fmt=json"
  @genres "/ws/2/genre/all?limit=100&offset=0&fmt=json"
  @roads_search "/ws/2/recording?query=recording%3A%22Roads%22%20AND%20artist%3A%22Portishead%22&limit=25&fmt=json"
  @tag_search "/ws/2/artist?query=tag%3A%22trip%20hop%22&limit=25&fmt=json"
  @day 86_400

  setup :database

  test "a second identical request makes no outgoing call" do
    answers = [
      {@portishead, "/ws/2/artist/", fixture("artist-portishead")},
      {@roads, "/ws/2/recording/", fixture("recording-roads")},
      {@genres, "/ws/2/genre/all", fixture("genres")},
      {@roads_search, "/ws/2/recording?", fixture("search-roads-dummy")},
      {@tag_search, "/ws/2/artist?", fixture("search-tag-trip-hop")}
    ]

    start(for {_, match, body} <- answers, do: %{match: match, body: body})

    for {{path, _, body}, calls} <- Enum.with_index(answers, 1), _ <- 1..2 do
      response = get(path)
      assert {response.status, response.body} == {200, body}
      assert response.headers["content-type"] == "application/json; charset=utf-8"
      assert length(calls()) == calls
    end

    # The same request, spelled in another way.
    assert get("/ws/2/artist?fmt=json&limit=25&query=tag:%22trip+hop%22").status == 200
    assert length(calls()) == 5
    for call <- calls(), do: assert(call.user_agent == "mbcache/0.1.0 ( tests@example.org )")

    assert List.last(calls()).target ==
             "/ws/2/artist?fmt=json&limit=25&query=tag%3A%22trip%20hop%22"
  end

  test "20 concurrent misses for one key make one call" do
    start([
      %{match: "/ws/2/artist/", delay: 300},
      %{match: "/ws/2/genre/", status: 500, delay: 300}
    ])

    assert together(List.duplicate(@portishead, 20)) == List.duplicate(200, 20)
    assert length(calls()) == 1
    # A failure is shared too.
    assert together(List.duplicate(@genres, 20)) == List.duplicate(503, 20)
    assert length(calls()) == 2
  end

  @tag timeout: 30_000
  test "outgoing calls are never closer than one second" do
    merged = "/ws/2/artist/00000000-0000-4000-8000-000000000001?fmt=json"

    start(
      [
        %{match: "000000000001", status: 301, location: @portishead},
        %{match: "/ws/2/artist/"},
        %{match: "/ws/2/genre/", status: 503, times: 1},
        %{match: "/ws/2/genre/"},
        %{match: "/ws/2/recording", delay: 500}
      ],
      min_interval: 1000,
      max_wait: 20_000
    )

    assert together([merged, @genres, @roads, @roads_search]) == [200, 200, 200, 200]
    calls = calls()
    assert length(calls) == 6

    for [earlier, later] <- Enum.chunk_every(calls, 2, 1, :discard) do
      # The second starts after the answer to the first, which takes half a second here.
      least = if earlier.target =~ "/ws/2/recording", do: 1500, else: 1000
      assert later.at - earlier.at >= least
    end
  end

  test "a slow miss answers 503 and the retry is a hit" do
    start([%{match: "/ws/2/artist/", body: ~s({"name":"Portishead"}), delay: 900}], max_wait: 300)
    {waited, slow} = timed(fn -> get(@portishead) end)
    assert slow.status == 503
    assert slow.headers["retry-after"] == "2"
    assert waited in 300..800

    Process.sleep(1200)
    assert %{status: 200, body: ~s({"name":"Portishead"})} = get(@portishead)
    assert length(calls()) == 1
  end

  test "an expired entry is served while MusicBrainz is down" do
    start([
      %{match: "/ws/2/artist/", body: ~s({"v":1}), times: 1},
      %{match: "/ws/2/artist/", status: 503, body: ~s({"error":"busy"})}
    ])

    get(@portishead)
    age(31 * @day)

    for _ <- 1..3 do
      assert %{status: 200, body: ~s({"v":1})} = get(@portishead)
      Process.sleep(100)
    end

    assert length(calls()) >= 2

    # Now nothing answers at all.
    stop_supervised!(:fake)
    for _ <- 1..3, do: assert(get(@portishead).body == ~s({"v":1}))
    assert get(@genres).status == 503
  end

  test "an expired entry is refreshed in the background" do
    start([
      %{match: "/ws/2/", body: ~s({"v":1}), times: 2},
      %{match: "/ws/2/", body: ~s({"v":2}), delay: 400}
    ])

    get(@portishead)
    get(@tag_search)

    # Seven days are too many for a search, and few for an entry.
    age(7 * @day + 5)
    assert get(@portishead).body == ~s({"v":1})
    {waited, expired} = timed(fn -> get(@tag_search) end)
    assert expired.body == ~s({"v":1})
    assert waited < 300
    assert get(@tag_search).body == ~s({"v":1})
    Process.sleep(800)
    assert get(@tag_search).body == ~s({"v":2})
    assert length(calls()) == 3

    age(23 * @day)
    assert get(@portishead).body == ~s({"v":1})
    wait_for_calls(4)
  end

  test "a failure is not stored and answers 503" do
    artist = &Map.put(&1, :match, "/ws/2/artist/")

    [
      %{status: 503, body: ~s({"error":"busy"}), times: 5},
      %{status: 429, times: 5},
      %{status: 500, times: 1},
      %{status: 403, times: 1},
      %{body: ~s({"name":"Porti), times: 1},
      %{body: "", times: 1},
      %{status: 404, body: "<html>no such page</html>", times: 1},
      %{status: 301, location: "https://example.org/ws/2/artist", times: 1},
      %{delay: 600, times: 1},
      %{body: ~s({"large":") <> String.duplicate("x", 16 * 1024 * 1024) <> ~s("}), times: 1},
      %{body: ~s({"name":"Portishead"})}
    ]
    |> Enum.map(artist)
    |> start(call_timeout: 300)

    # A busy MusicBrainz is asked five times.
    for calls <- [5, 10, 11, 12, 13, 14, 15, 16, 17, 18] do
      response = get(@portishead)
      assert response.status == 503
      assert response.headers["retry-after"]
      assert length(calls()) == calls
      assert stored() == 0
    end

    assert get(@portishead).body == ~s({"name":"Portishead"})
    assert stored() == 1
  end

  test "MusicBrainz's own 404 is kept for a day" do
    missing =
      ~s({"help":"For usage, please see: https://musicbrainz.org/development/mmd","error":"Not Found"})

    start([
      %{match: "/ws/2/artist/", status: 404, body: missing, times: 1},
      %{match: "/ws/2/artist/"}
    ])

    for _ <- 1..2, do: assert(%{status: 404, body: ^missing} = get(@portishead))
    assert length(calls()) == 1
    age(@day)
    assert get(@portishead).status == 404
    wait_for_calls(2)
    Process.sleep(200)
    assert get(@portishead).status == 200
  end

  test "a request that MusicBrainz refuses is passed on, not stored" do
    body = ~s({"error":"bogus is not a valid inc parameter for the artist resource."})
    start([%{match: "/ws/2/artist/", status: 400, body: body}])
    assert %{status: 400, body: ^body} = get(@portishead)
    assert stored() == 0
  end

  test "a merged MBID is stored under the requested key" do
    merged = "/ws/2/artist/00000000-0000-4000-8000-000000000001?fmt=json&inc=genres"
    loop = "/ws/2/artist/00000000-0000-4000-8000-000000000002?fmt=json"

    start([
      %{match: "000000000001", status: 301, location: @portishead},
      %{match: "000000000002", status: 301, location: loop},
      %{match: "/ws/2/artist/", body: ~s({"name":"Portishead"})}
    ])

    for _ <- 1..2, do: assert(get(merged).body == ~s({"name":"Portishead"}))
    assert length(calls()) == 2
    # The target was not asked for, so it is not stored.
    get(@portishead)
    assert length(calls()) == 3

    assert get(loop).status == 503
    assert length(calls()) == 7
  end

  test "a full queue answers 503 at once" do
    start([%{match: "/ws/2/", delay: 1000}], queue_size: 2, max_wait: 100)
    path = &"/ws/2/artist/00000000-0000-4000-8000-00000000000#{&1}?fmt=json"
    asking = ~s({"error":"still asking MusicBrainz, try again"})

    # The first one is being fetched and two more wait.
    for i <- 0..2, do: assert(%{status: 503, body: ^asking} = get(path.(i)))
    full = get(path.(3))
    assert {full.status, full.body} == {503, ~s({"error":"too many requests are waiting"})}
    assert full.headers["retry-after"] == "4"
    # One that waits already is not turned away.
    assert get(path.(2)).body == asking
  end

  test "only GET and known routes are served" do
    start([])

    for method <- [:post, :put, :delete, :head] do
      response = request(method, @portishead)
      assert response.status == 405
      assert response.headers["allow"] == "GET"
    end

    for path <- ~w(/ /ws/2/collection?fmt=json /ws/2/artist/x?fmt=json /ws/2/artist?query=x
                   /ws/2/artist?query=%zz&fmt=json),
        do: assert(get(path).status == 400)

    assert calls() == []
  end

  test "stored answers are served while many clients wait" do
    start([%{match: "/ws/2/artist/"}, %{match: "/ws/2/genre/", delay: 2500}])
    get(@portishead)
    url = url()
    crowd = Task.async(fn -> together(List.duplicate(@genres, 500), url) end)
    Process.sleep(1000)
    {waited, hit} = timed(fn -> get(@portishead) end)
    assert hit.status == 200
    assert waited < 500
    assert Task.await(crowd, 10_000) == List.duplicate(200, 500)
    assert length(calls()) == 2
  end

  test "a service without the lock serves stored answers but makes no calls", %{admin: admin} do
    # Another copy has it, which can be of an older version.
    Postgrex.query!(admin, "select pg_advisory_lock(58831)", [])
    start([%{match: "/ws/2/"}])

    Postgrex.query!(
      admin,
      "insert into responses values (sha256($1::text::bytea), $1, 200, '{}')",
      ["/ws/2/artist/8f6bd1e4-fbe1-4f50-aa9b-94c450ec0f11?fmt=json&inc=genres"]
    )

    assert get(@portishead).status == 200
    assert get(@genres).status == 503
    assert calls() == []

    Postgrex.query!(admin, "select pg_advisory_unlock(58831)", [])
    assert get(@genres).status == 200
  end

  test "the service recovers when its database connections drop", %{admin: admin} do
    start([%{match: "/ws/2/"}])
    get(@portishead)

    Postgrex.query!(
      admin,
      "select pg_terminate_backend(pid) from pg_stat_activity where datname = current_database() and pid <> pg_backend_pid()",
      []
    )

    assert Enum.any?(1..10, fn _ -> get(@genres).status == 200 end)
    assert length(calls()) == 2
  end

  test "clients that arrive as a fetch ends make no second call" do
    start([%{match: "/ws/2/"}])

    for i <- 10..39 do
      path = "/ws/2/artist/00000000-0000-4000-8000-0000000000#{i}?fmt=json"
      assert Enum.uniq(together(List.duplicate(path, 8))) == [200]
    end

    assert length(calls()) == 30
  end

  test "a busy MusicBrainz is asked again" do
    merged = "/ws/2/artist/00000000-0000-4000-8000-000000000001?fmt=json&inc=genres"

    start([
      %{match: "000000000001", status: 503, times: 2},
      %{match: "000000000001", status: 301, location: @portishead},
      %{match: "/ws/2/artist/8f6bd1e4", status: 429, times: 2},
      %{match: "/ws/2/artist/8f6bd1e4", body: ~s({"name":"Portishead"})}
    ])

    assert get(merged).body == ~s({"name":"Portishead"})
    # The redirect is not asked for again.
    assert length(calls()) == 6
  end

  test "a stuck database does not hold up a client", %{admin: admin} do
    start([%{match: "/ws/2/"}])
    get(@portishead)
    Postgrex.query!(admin, "begin", [])
    Postgrex.query!(admin, "lock table responses", [])
    {waited, stuck} = timed(fn -> get(@portishead) end)
    assert stuck.status == 503
    assert waited < 3000
    Postgrex.query!(admin, "rollback", [])
    assert get(@portishead).status == 200
  end

  test "expired entries are refreshed with the smallest queue too" do
    start([%{match: "/ws/2/"}], queue_size: 1)
    get(@portishead)
    age(31 * @day)
    get(@portishead)
    wait_for_calls(2)
  end
end
