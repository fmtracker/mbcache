defmodule Mbcache.Upstream do
  @moduledoc "One call to MusicBrainz."

  # The largest answer kept, far above any seen.
  @max_body 16 * 1024 * 1024

  @doc """
  `{:ok, status, body}` for an answer, 400 when MusicBrainz says that the request itself is wrong.
  `{:moved, target}` has the path and query to ask instead. All errors are temporary.
  """
  def get(target, config) do
    base = URI.parse(config.upstream_url)
    deadline = now() + config.call_timeout

    # A redirect is another call, and must wait for its own turn. So is the next one, which may be
    # hours away: this connection is not kept.
    headers = [{"user-agent", user_agent(config)}, {"connection", "close"}]

    options = [
      mode: :passive,
      protocols: [:http1],
      transport_opts: [timeout: config.call_timeout, inet6: true]
    ]

    with {:ok, conn} <-
           Mint.HTTP.connect(String.to_existing_atom(base.scheme), base.host, base.port, options) do
      try do
        with {:ok, conn, _ref} <-
               Mint.HTTP.request(conn, "GET", (base.path || "") <> target, headers, nil),
             {:ok, reply} <-
               receive_all(conn, deadline, %{status: nil, headers: [], body: [], size: 0}) do
          answer(reply, config.upstream_url)
        else
          {:error, _conn, error} -> {:error, error}
          {:error, error} -> {:error, error}
        end
      after
        Mint.HTTP.close(conn)
      end
    end
  end

  defp receive_all(conn, deadline, reply) do
    case Mint.HTTP.recv(conn, 0, max(deadline - now(), 0)) do
      {:ok, conn, parts} -> take(parts, conn, deadline, reply)
      {:error, _conn, error, _parts} -> {:error, error}
    end
  end

  defp take([], conn, deadline, reply), do: receive_all(conn, deadline, reply)

  defp take([part | rest], conn, deadline, reply) do
    case part do
      {:status, _, status} ->
        take(rest, conn, deadline, %{reply | status: status})

      {:headers, _, headers} ->
        take(rest, conn, deadline, %{reply | headers: reply.headers ++ headers})

      {:data, _, data} when reply.size + byte_size(data) > @max_body ->
        {:error, :too_large}

      {:data, _, data} ->
        size = reply.size + byte_size(data)
        take(rest, conn, deadline, %{reply | body: [reply.body | data], size: size})

      {:done, _} ->
        {:ok, reply}

      {:error, _, error} ->
        {:error, error}
    end
  end

  defp answer(%{status: status} = reply, _base) when status in [200, 400, 404] do
    body = IO.iodata_to_binary(reply.body)
    if json?(body), do: {:ok, status, body}, else: {:error, :bad_response}
  end

  defp answer(%{status: status} = reply, base) when status in [301, 302, 303, 307, 308] do
    with {_, location} <- List.keyfind(reply.headers, "location", 0),
         target when is_binary(target) <- target_of(base, location) do
      {:moved, target}
    else
      _ -> {:error, :bad_response}
    end
  end

  defp answer(%{status: status}, _base) when status in [429, 503], do: {:error, :busy}
  defp answer(%{status: status}, _base), do: {:error, {:status, status}}

  @doc "The part of a redirect to ask from `base`; nil when it leads elsewhere."
  def target_of(base, location) do
    [whole | _] = String.split(location, "#", parts: 2)

    target =
      with false <- String.starts_with?(whole, "/"),
           {host, _} <- authority(base),
           {other, rest} <- authority(whole),
           true <- String.downcase(host, :ascii) == String.downcase(other, :ascii) do
        rest
      else
        true -> whole
        _ -> ""
      end

    if String.starts_with?(target, "/ws/2/"), do: target
  end

  # Not `URI`, which would take the host out of `musicbrainz.org@example.org`.
  defp authority(url) do
    with [_, rest] <- String.split(url, "://", parts: 2) do
      [host | path] = String.split(rest, "/", parts: 2)
      {host, "/" <> Enum.join(path)}
    end
  end

  @doc "Reads it all and keeps nothing, as an answer in terms is many times its size in bytes."
  def json?(body) do
    nothing = fn _ -> nil end

    callbacks = %{
      array_start: nothing,
      array_push: fn _, _ -> nil end,
      array_finish: fn _, old -> {nil, old} end,
      object_start: nothing,
      object_push: fn _, _, _ -> nil end,
      object_finish: fn _, old -> {nil, old} end,
      string: nothing,
      integer: nothing,
      float: nothing
    }

    {_, _, rest} = :json.decode(body, nil, callbacks)
    rest =~ ~r/\A[ \t\r\n]*\z/
  rescue
    ErlangError -> false
  end

  defp user_agent(config),
    do: "mbcache/#{Application.spec(:mbcache, :vsn)} ( #{config.contact} )"

  defp now, do: System.monotonic_time(:millisecond)
end
