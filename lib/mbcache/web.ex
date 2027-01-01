defmodule Mbcache.Web do
  @moduledoc "The HTTP side: stored answers at once, everything else through the fetcher."
  @behaviour Plug
  require Logger

  alias Mbcache.{Counts, Fetcher, Request, Store}

  @impl true
  def init(config), do: config

  @impl true
  def call(%{method: "GET"} = conn, config) do
    deadline = now() + config.max_wait
    accept = conn |> Plug.Conn.get_req_header("accept") |> Enum.join(",")

    case Request.parse(conn.request_path, conn.query_string, accept) do
      {:ok, wanted} -> answer(conn, config, wanted, deadline)
      # Not 404, which would say that MusicBrainz does not have it.
      {:error, problem} -> error(conn, 400, refusal(problem))
    end
  end

  def call(conn, _config), do: error(conn, 405, "only GET is supported", [{"allow", "GET"}])

  defp refusal(:unknown_route), do: "this cache does not serve that route"
  defp refusal(:invalid_query), do: "malformed percent escape"
  defp refusal(:not_json), do: "only fmt=json is supported"
  defp refusal(:needs_login), do: "data of one user is not supported"

  defp answer(conn, config, wanted, deadline) do
    case Store.get(wanted.target) do
      {:ok, {status, body, _} = entry} ->
        if Fetcher.fresh?(config, wanted, entry) do
          Counts.add(config.counts, :hits)
        else
          Counts.add(config.counts, :stale)
          Fetcher.refresh(wanted)
        end

        send_json(conn, status, body)

      {:ok, nil} ->
        Counts.add(config.counts, :misses)

        case Fetcher.fetch(wanted, max(deadline - now(), 0)) do
          {:ok, status, body} -> send_json(conn, status, body)
          :failed -> unavailable(conn, config, "MusicBrainz is not available")
          :pending -> unavailable(conn, config, "still asking MusicBrainz, try again")
          :full -> unavailable(conn, config, "too many requests are waiting")
        end

      {:error, error} ->
        Logger.warning("could not answer: #{Fetcher.name(error)}")
        unavailable(conn, config, "temporarily unavailable")
    end
  end

  defp unavailable(conn, config, message) do
    # About when a fetch that starts to wait now is done.
    wait = Counts.get(config.counts, :waiting) + 2
    error(conn, 503, message, [{"retry-after", Integer.to_string(wait)}])
  end

  defp error(conn, status, message, headers \\ []),
    do: send_json(conn, status, [~s({"error":"), message, ~s("})], headers)

  defp send_json(conn, status, body, headers \\ []) do
    headers = [{"content-type", "application/json; charset=utf-8"} | headers]
    Plug.Conn.send_resp(%{conn | resp_headers: headers}, status, body)
  end

  defp now, do: System.monotonic_time(:millisecond)
end
