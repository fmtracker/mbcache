defmodule Mbcache do
  @moduledoc "A cache in front of the MusicBrainz web service."
  use Supervisor

  alias Mbcache.{Config, Counts, Fetcher, Store, Web}

  def start_link(%Config{} = config), do: Supervisor.start_link(__MODULE__, config)

  @impl true
  def init(config) do
    config = %{config | counts: Counts.new()}
    {ip, port} = config.listen

    children = [
      Store.pool(config),
      Store.session(config),
      %{id: :table, start: {Store, :create_table, []}},
      {Fetcher, config},
      {
        Bandit,
        # Room for a long search in the request line.
        # Each acceptor has a supervisor of its own, and the default is 100 of them.
        plug: {Web, config},
        ip: ip,
        port: port,
        http_options: [compress: false],
        http_1_options: [max_request_line_length: 16 * 1024],
        http_2_options: [enabled: false],
        websocket_options: [enabled: false],
        thousand_island_options: [
          num_acceptors: 8,
          num_connections: 2048,
          shutdown_timeout: 5_000
        ]
      }
    ]

    # The fetcher needs its connections, and clients need the fetcher.
    Supervisor.init(children, strategy: :rest_for_one)
  end
end
