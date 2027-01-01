defmodule Mbcache.UpstreamTest do
  use ExUnit.Case, async: true
  alias Mbcache.Upstream

  test "a redirect stays with MusicBrainz" do
    base = "https://musicbrainz.org"
    target = "/ws/2/release/114bdc29-02ca-45e8-83cb-9b2dae354e20?inc=genres&fmt=json"
    assert Upstream.target_of(base, base <> target) == target
    assert Upstream.target_of(base, "https://MusicBrainz.org" <> target) == target
    assert Upstream.target_of(base, target <> "#top") == target

    for location <- [
          "https://example.org" <> target,
          "https://musicbrainz.org@example.org" <> target,
          "//example.org" <> target,
          "https://musicbrainz.org/login",
          "https://musicbrainz.org",
          ""
        ],
        do: assert(Upstream.target_of(base, location) == nil)
  end

  test "only whole JSON is an answer" do
    for body <- [~s({"a":[1,-2.5e400,{"b":null}],"c":"é"}\n), "[]", "1", ~s("x")],
        do: assert(Upstream.json?(body))

    for body <- ["", " ", ~s({"name":"Porti), "<html>", "{} {}", "[1,]", <<?", 0xFF, ?">>],
        do: refute(Upstream.json?(body))
  end
end
