defmodule Mbcache.Config do
  @moduledoc "The settings, from the environment."

  @day 86_400

  @enforce_keys [:database, :contact]
  defstruct [
    # Options for Postgrex.
    :database,
    # An email address or URL for the User-Agent, which MusicBrainz asks for.
    :contact,
    # Set when the service starts.
    :counts,
    listen: {{127, 0, 0, 1}, 5883},
    upstream_url: "https://musicbrainz.org",
    # How long an answer counts as fresh, in seconds.
    entry_ttl: 30 * @day,
    search_ttl: 7 * @day,
    not_found_ttl: 1 * @day,
    # How many fetches may wait for their turn.
    queue_size: 100,

    # Not in the environment: MusicBrainz and the first client set these. In milliseconds.
    # From the end of one outgoing call to the start of the next.
    min_interval: 1_000,
    # How long a client waits for an answer that is not stored.
    max_wait: 8_000,
    # How long one outgoing call may take.
    call_timeout: 30_000
  ]

  @variables [
    {"MBCACHE_DATABASE_URL", :database},
    {"MBCACHE_CONTACT", :contact},
    {"MBCACHE_LISTEN", :listen},
    {"MBCACHE_UPSTREAM_URL", :upstream_url},
    {"MBCACHE_ENTRY_DAYS", :entry_ttl},
    {"MBCACHE_SEARCH_DAYS", :search_ttl},
    {"MBCACHE_NOT_FOUND_DAYS", :not_found_ttl},
    {"MBCACHE_QUEUE_SIZE", :queue_size}
  ]

  @doc "An empty variable counts as unset. The problem names the variable, never its value."
  def from_env(env) do
    Enum.reduce_while(@variables, {:ok, %{}}, fn {name, key}, {:ok, found} ->
      case env[name] do
        unset when unset in [nil, ""] and key in [:database, :contact] ->
          {:halt, {:error, "#{name} is required"}}

        unset when unset in [nil, ""] ->
          {:cont, {:ok, found}}

        text ->
          case parse(key, text) do
            {:ok, value} -> {:cont, {:ok, Map.put(found, key, value)}}
            :error -> {:halt, {:error, "#{name} is not valid"}}
          end
      end
    end)
    |> case do
      {:ok, found} -> {:ok, struct!(__MODULE__, found)}
      error -> error
    end
  end

  @doc "What Postgrex needs to know, from a URL."
  def database(url) do
    with {:ok, %URI{scheme: scheme, host: host} = uri}
         when scheme in ["postgres", "postgresql"] and host not in [nil, ""] <- URI.new(url),
         {:ok, ssl} <- ssl(URI.decode_query(uri.query || "")) do
      [user | password] = String.split(uri.userinfo || "postgres", ":", parts: 2)
      user = URI.decode(user)

      name =
        case uri.path do
          path when path in [nil, "", "/"] -> user
          "/" <> path -> URI.decode(path)
        end

      {:ok,
       [hostname: host, port: uri.port || 5432, username: user, database: name, ssl: ssl] ++
         Enum.map(password, &{:password, URI.decode(&1)})}
    else
      _ -> :error
    end
  rescue
    # A bad percent escape.
    ArgumentError -> :error
  end

  # An option that is not known may be one that keeps the connection safe.
  defp ssl(query) when query == %{}, do: {:ok, false}
  defp ssl(%{"sslmode" => "disable"} = query) when map_size(query) == 1, do: {:ok, false}

  defp ssl(%{"sslmode" => "require"} = query) when map_size(query) == 1,
    do: {:ok, [verify: :verify_none]}

  defp ssl(%{"sslmode" => "verify-full"} = query) when map_size(query) == 1, do: {:ok, true}
  defp ssl(_), do: :error

  defp parse(:database, text), do: database(text)

  # It becomes part of a header.
  defp parse(:contact, text), do: if(text =~ ~r/\A[ -~]+\z/, do: {:ok, text}, else: :error)

  defp parse(:listen, text) do
    with [_, host, port] <- Regex.run(~r/\A(?|\[(.+)\]|([^:]+)):(\d{1,5})\z/, text),
         {:ok, ip} <- :inet.parse_strict_address(String.to_charlist(host)),
         {:ok, port} <- number(port, 0..65_535) do
      {:ok, {ip, port}}
    else
      _ -> :error
    end
  end

  defp parse(:upstream_url, text) do
    url = String.trim_trailing(text, "/")

    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host}}
      when scheme in ["http", "https"] and host not in [nil, ""] ->
        {:ok, url}

      _ ->
        :error
    end
  end

  defp parse(:queue_size, text), do: number(text, 1..4_294_967_295)

  defp parse(_days, text) do
    with {:ok, days} <- number(text, 0..65_535), do: {:ok, days * @day}
  end

  defp number(text, range) do
    case Integer.parse(text) do
      {number, ""} -> if number in range, do: {:ok, number}, else: :error
      _ -> :error
    end
  end
end
