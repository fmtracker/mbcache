defmodule Mbcache.Harness do
  @moduledoc "An empty database, a fake MusicBrainz and the service between them."
  import ExUnit.Callbacks

  defmodule Fake do
    @moduledoc "Canned answers, and a record of what was asked."
    @behaviour Plug

    @impl true
    def init(routes), do: routes

    @impl true
    def call(conn, agent) do
      target = conn.request_path <> "?" <> conn.query_string
      [user_agent] = Plug.Conn.get_req_header(conn, "user-agent")
      call = %{target: target, user_agent: user_agent, at: System.monotonic_time(:millisecond)}

      route =
        Agent.get_and_update(agent, fn {routes, calls} ->
          index = Enum.find_index(routes, &(&1[:times] != 0 and target =~ &1.match))
          route = if index, do: Enum.at(routes, index), else: %{status: 500}

          routes =
            if route[:times],
              do: List.update_at(routes, index, &%{&1 | times: &1.times - 1}),
              else: routes

          {route, {routes, [call | calls]}}
        end)

      Process.sleep(route[:delay] || 0)

      conn =
        if route[:location],
          do: Plug.Conn.put_resp_header(conn, "location", route.location),
          else: conn

      Plug.Conn.send_resp(conn, route[:status] || 200, route[:body] || "{}")
    end
  end

  def database(_context) do
    url = System.get_env("TEST_DATABASE_URL") || raise "run through scripts/with-postgres.sh"
    {:ok, options} = Mbcache.Config.database(url)
    name = "mbcache_t_#{System.unique_integer([:positive])}"
    exec(options, "create database #{name}")
    on_exit(fn -> exec(options, "drop database #{name} with (force)") end)
    options = Keyword.put(options, :database, name)
    admin = start_supervised!({Postgrex, [pool_size: 1] ++ options}, id: :admin)
    Process.put(:admin, admin)
    Process.put(:database, options)
    {:ok, admin: admin}
  end

  defp exec(options, sql) do
    {:ok, conn} = Postgrex.start_link([pool_size: 1] ++ options)
    Postgrex.query!(conn, sql, [])
    GenServer.stop(conn)
  end

  @doc "Calls follow each other fast unless a test asks for the real pace."
  def start(routes, options \\ []) do
    agent = start_supervised!({Agent, fn -> {routes, []} end})
    plug = {Fake, agent}

    fake =
      start_supervised!(
        {Bandit,
         plug: plug,
         ip: :loopback,
         port: 0,
         startup_log: false,
         thousand_island_options: [shutdown_timeout: 10]},
        id: :fake
      )

    Process.put(:agent, agent)
    defaults = [min_interval: 1, listen: {{127, 0, 0, 1}, 0}]

    config =
      struct!(
        %Mbcache.Config{
          database: Process.get(:database),
          contact: "tests@example.org",
          upstream_url: "http://127.0.0.1:#{port(fake)}"
        },
        defaults ++ options
      )

    service = start_supervised!({Mbcache, config})
    children = Supervisor.which_children(service)
    {_, web, _, _} = Enum.find(children, &match?({{Bandit, _}, _, _, _}, &1))
    Process.put(:url, "http://127.0.0.1:#{port(web)}")
  end

  defp port(server) do
    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    port
  end

  def get(path), do: request(:get, path)

  def request(method, path), do: request(method, url(), path)

  def url, do: Process.get(:url)

  defp request(method, url, path) do
    %URI{host: host, port: port} = URI.parse(url)

    {:ok, conn} =
      Mint.HTTP.connect(:http, host, port, mode: :passive, skip_target_validation: true)

    method = method |> to_string() |> String.upcase()
    {:ok, conn, _} = Mint.HTTP.request(conn, method, path, [{"connection", "close"}], "")
    receive_all(conn, %{body: ""})
  end

  defp receive_all(conn, response) do
    {:ok, conn, parts} = Mint.HTTP.recv(conn, 0, 30_000)

    response =
      Enum.reduce(parts, response, fn
        {:status, _, status}, response -> Map.put(response, :status, status)
        {:headers, _, headers}, response -> Map.put(response, :headers, Map.new(headers))
        {:data, _, data}, response -> %{response | body: response.body <> data}
        {:done, _}, response -> Map.put(response, :done, true)
      end)

    if response[:done], do: response, else: receive_all(conn, response)
  end

  @doc "The statuses for all these requests, made at once."
  def together(paths, url \\ url()) do
    paths
    |> Enum.map(&Task.async(fn -> request(:get, url, &1).status end))
    |> Task.await_many(25_000)
  end

  def calls, do: Process.get(:agent) |> Agent.get(&elem(&1, 1)) |> Enum.reverse()

  def wait_for_calls(wanted) do
    Enum.find(1..500, fn _ -> length(calls()) >= wanted or Process.sleep(10) != :ok end) ||
      raise "too few calls"
  end

  @doc "Makes every stored answer this much older."
  def age(seconds) do
    sql = "update responses set fetched_at = fetched_at - make_interval(secs => $1)"
    Postgrex.query!(Process.get(:admin), sql, [seconds])
  end

  def stored do
    %{rows: [[count]]} =
      Postgrex.query!(Process.get(:admin), "select count(*) from responses", [])

    count
  end

  def timed(fun) do
    {micros, result} = :timer.tc(fun)
    {div(micros, 1000), result}
  end

  def fixture(name), do: File.read!("test/fixtures/#{name}.json")
end
