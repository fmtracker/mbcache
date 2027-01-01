defmodule Mbcache.RequestTest do
  use ExUnit.Case, async: true
  alias Mbcache.Request

  @id "8f6bd1e4-fbe1-4f50-aa9b-94c450ec0f11"

  test "spellings of one request share an address" do
    for query <- [
          ~s(query=tag:"trip+hop"&limit=25&fmt=json),
          "fmt=json&limit=25&query=tag%3a%22trip%20hop%22",
          "&limit=25&&query=tag:%22trip%20hop%22&fmt=json"
        ] do
      assert {:ok, wanted} = Request.parse("/ws/2/artist", query)
      assert wanted.target == "/ws/2/artist?fmt=json&limit=25&query=tag%3A%22trip%20hop%22"
      assert wanted.kind == :search
    end

    assert {:ok, lookup} =
             Request.parse("/ws/2/artist/#{String.upcase(@id)}", "inc=genres", "application/json")

    assert lookup.target == "/ws/2/artist/#{@id}?fmt=json&inc=genres"
    assert lookup.kind == :entry

    assert {:ok, genres} = Request.parse("/ws/2/genre/all", "limit=100&offset=0&fmt=json")
    assert genres.target == "/ws/2/genre/all?fmt=json&limit=100&offset=0"
  end

  test "signs and bytes that are not text stay part of the value" do
    for query <- ["query=a%2Bb%26c", "query=%FF%00", "query"] do
      assert {:ok, wanted} = Request.parse("/ws/2/artist", query <> "&fmt=json")
      value = if query == "query", do: "query=", else: query
      assert wanted.target == "/ws/2/artist?fmt=json&" <> value
    end
  end

  test "anything else is refused" do
    for path <-
          ~w(/ /ws/2 /ws/2/ /ws/1/artist /ws/2/collection /ws/2/artist/ /ws/2/artist/all
             /ws/2/artist/#{@id}/tags /ws/2/artist/../release
             /ws/2/artist/8f6bd1e4-fbe1-4f50-aa9b-94c450ec0f1%) ++ ["/ws/2/artist/#{@id}\n"] do
      assert Request.parse(path, "fmt=json") == {:error, :unknown_route}
    end

    for query <- ["", "fmt=xml", "fmt=json&fmt=xml"],
        do: assert(Request.parse("/ws/2/artist", query, "*/*") == {:error, :not_json})

    for query <- ["query=%", "query=%2", "query=%zz", "query=%2&fmt=json"],
        do:
          assert(Request.parse("/ws/2/artist", "fmt=json&" <> query) == {:error, :invalid_query})

    assert Request.parse("/ws/2/artist/#{@id}", "inc=genres+user-tags&fmt=json") ==
             {:error, :needs_login}
  end
end
