defmodule Mbcache.ConfigTest do
  use ExUnit.Case, async: true
  alias Mbcache.Config

  @required %{
    "MBCACHE_DATABASE_URL" => "postgresql://mbcache@127.0.0.1/cache",
    "MBCACHE_CONTACT" => "me@example.org"
  }

  test "the database and a contact are required and the rest has defaults" do
    for name <- Map.keys(@required),
        missing <- [Map.delete(@required, name), %{@required | name => ""}] do
      assert Config.from_env(missing) == {:error, "#{name} is required"}
    end

    assert {:ok, config} = Config.from_env(@required)
    assert config.listen == {{127, 0, 0, 1}, 5883}
    assert config.upstream_url == "https://musicbrainz.org"

    assert {config.entry_ttl, config.search_ttl, config.not_found_ttl} ==
             {2_592_000, 604_800, 86_400}

    assert {config.min_interval, config.max_wait, config.queue_size} == {1000, 8000, 100}
  end

  test "variables override the defaults" do
    assert {:ok, config} =
             Config.from_env(
               Map.merge(@required, %{
                 "MBCACHE_LISTEN" => "[::1]:80",
                 "MBCACHE_UPSTREAM_URL" => "http://127.0.0.1:9/",
                 "MBCACHE_SEARCH_DAYS" => "2"
               })
             )

    assert config.listen == {{0, 0, 0, 0, 0, 0, 0, 1}, 80}
    assert config.upstream_url == "http://127.0.0.1:9"
    assert config.search_ttl == 172_800
  end

  test "bad values are rejected, and not repeated" do
    for {name, value} <- [
          {"MBCACHE_LISTEN", "localhost"},
          {"MBCACHE_LISTEN", "localhost:80"},
          {"MBCACHE_LISTEN", "127.0.0.1:70000"},
          {"MBCACHE_CONTACT", "a\r\nb"},
          {"MBCACHE_ENTRY_DAYS", "-1"},
          {"MBCACHE_QUEUE_SIZE", "0"},
          {"MBCACHE_UPSTREAM_URL", "musicbrainz"},
          {"MBCACHE_DATABASE_URL", "mysql://x/y"},
          {"MBCACHE_DATABASE_URL", "postgresql://x/y?sslmode=prefer"}
        ] do
      assert Config.from_env(Map.put(@required, name, value)) == {:error, "#{name} is not valid"}
    end
  end

  test "a database URL" do
    assert {:ok, options} =
             Config.database("postgresql://a%40b:p%3Aw:x@db:5433/my%20db?sslmode=verify-full")

    assert Map.new(options) == %{
             hostname: "db",
             port: 5433,
             username: "a@b",
             password: "p:w:x",
             database: "my db",
             ssl: true
           }

    assert {:ok, options} = Config.database("postgres://me@db")

    assert Map.new(options) == %{
             hostname: "db",
             port: 5432,
             username: "me",
             database: "me",
             ssl: false
           }
  end
end
