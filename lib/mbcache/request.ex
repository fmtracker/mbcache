defmodule Mbcache.Request do
  @moduledoc "Turns what a client asked into the one address that is stored and asked upstream."

  # Path and query, with the parameters sorted and encoded in one way; and `:entry` or `:search`.
  @enforce_keys [:target, :kind]
  defstruct [:target, :kind]

  @entities ~w(area artist event genre instrument label place recording release release-group
               series work)

  @doc "`accept` is the header of that name, the other way to ask MusicBrainz for JSON."
  def parse(path, query, accept \\ "") do
    with {:ok, path, lookup?} <- route(path),
         {:ok, params} <- params(query),
         :ok <- check(params, accept) do
      search? = not lookup? and List.keymember?(params, "query", 0)
      params = [{"fmt", "json"} | List.keydelete(params, "fmt", 0)]

      query =
        params |> Enum.sort() |> Enum.map_join("&", fn {k, v} -> [encode(k), ?=, encode(v)] end)

      {:ok,
       %__MODULE__{target: path <> "?" <> query, kind: if(search?, do: :search, else: :entry)}}
    end
  end

  defp route("/ws/2/" <> rest) do
    case String.split(rest, "/", parts: 2) do
      [entity] when entity in @entities ->
        {:ok, "/ws/2/" <> entity, false}

      ["genre", "all"] ->
        {:ok, "/ws/2/genre/all", true}

      [entity, id] when entity in @entities ->
        if id =~ ~r/\A[[:xdigit:]]{8}(-[[:xdigit:]]{4}){3}-[[:xdigit:]]{12}\z/,
          do: {:ok, "/ws/2/#{entity}/#{String.downcase(id, :ascii)}", true},
          else: {:error, :unknown_route}

      _ ->
        {:error, :unknown_route}
    end
  end

  defp route(_), do: {:error, :unknown_route}

  defp params(query) do
    {:ok,
     for part <- String.split(query, "&", trim: true) do
       [name | value] = String.split(part, "=", parts: 2)
       {decode(name), decode(List.first(value, ""))}
     end}
  catch
    :invalid -> {:error, :invalid_query}
  end

  defp check(params, accept) do
    formats = for {"fmt", value} <- params, uniq: true, do: value

    cond do
      # One user's own tags and ratings, which must not reach others.
      Enum.any?(params, &personal?/1) -> {:error, :needs_login}
      formats == ["json"] -> :ok
      formats == [] and accept =~ "application/json" -> :ok
      true -> {:error, :not_json}
    end
  end

  defp personal?({"inc", value}),
    do: value |> String.split(" ") |> Enum.any?(&String.starts_with?(&1, "user-"))

  defp personal?(_), do: false

  # Not `URI.decode_www_form/1`: it lets some broken escapes through.
  defp decode(text), do: decode(text, "")
  defp decode(<<>>, out), do: out
  defp decode(<<?+, rest::binary>>, out), do: decode(rest, <<out::binary, ?\s>>)

  defp decode(<<?%, high, low, rest::binary>>, out),
    do: decode(rest, <<out::binary, digit(high)::4, digit(low)::4>>)

  defp decode(<<?%, _::binary>>, _out), do: throw(:invalid)
  defp decode(<<byte, rest::binary>>, out), do: decode(rest, <<out::binary, byte>>)

  defp digit(c) when c in ?0..?9, do: c - ?0
  defp digit(c) when c in ?a..?f, do: c - ?a + 10
  defp digit(c) when c in ?A..?F, do: c - ?A + 10
  defp digit(_), do: throw(:invalid)

  defp encode(text), do: URI.encode(text, &URI.char_unreserved?/1)
end
