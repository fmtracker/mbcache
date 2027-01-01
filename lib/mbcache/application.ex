defmodule Mbcache.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    case Mbcache.Config.from_env(System.get_env()) do
      {:ok, config} ->
        Mbcache.start_link(config)

      {:error, problem} ->
        IO.puts(:stderr, "configuration error: #{problem}")
        System.halt(2)
    end
  end
end
