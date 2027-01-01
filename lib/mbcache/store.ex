defmodule Mbcache.Store do
  @moduledoc "The stored answers."

  alias __MODULE__.Session

  # Enough for thousands of lookups a second; PostgreSQL has a process for each.
  @connections 8

  def pool(config), do: connections(config, __MODULE__, @connections)

  @doc "One connection of its own, which holds the lock of whoever calls MusicBrainz."
  def session(config), do: connections(config, Session, 1)

  # A client gives up after 10 s, so neither a busy nor a stuck database may use that up.
  defp connections(config, name, size) do
    options = [
      name: name,
      pool_size: size,
      timeout: 2_000,
      queue_target: 1_000,
      queue_interval: 1_000,
      parameters: [statement_timeout: "1000"]
    ]

    Supervisor.child_spec({Postgrex, options ++ config.database}, id: name)
  end

  @doc "Runs once, as a step of the start."
  def create_table do
    {:ok, _} =
      Postgrex.transaction(__MODULE__, fn conn ->
        # Two services starting at once would both try to create it.
        Postgrex.query!(conn, "select pg_advisory_xact_lock(58830)", [])

        # The hash is the key because an index cannot hold every search.
        Postgrex.query!(
          conn,
          """
          create table if not exists responses (
            target_hash bytea primary key, target text not null, status smallint not null,
            body bytea not null, fetched_at timestamptz not null default now())
          """,
          []
        )
      end)

    :ignore
  end

  @doc "The answer as `{status, body, age in seconds}`, or nil."
  def get(target) do
    sql = """
    select status, body, extract(epoch from now() - fetched_at)::bigint
    from responses where target_hash = $1
    """

    with {:ok, result} <-
           Postgrex.query(__MODULE__, sql, [hash(target)], cache_statement: "get") do
      case result.rows do
        [[status, body, age]] -> {:ok, {status, body, age}}
        [] -> {:ok, nil}
      end
    end
  end

  def put(target, status, body) do
    sql = """
    insert into responses (target_hash, target, status, body) values ($1, $2, $3, $4)
    on conflict (target_hash) do update
    set status = excluded.status, body = excluded.body, fetched_at = excluded.fetched_at
    """

    Postgrex.query(__MODULE__, sql, [hash(target), target, status, body])
  end

  @doc """
  Whether this service may call MusicBrainz: it `:held` the lock already, has just `:taken` it, or
  another service has it. The lock ends with its connection, so this is asked before every call.
  """
  def lock do
    sql = """
    select case
      when exists (select from pg_locks where locktype = 'advisory' and granted
        and pid = pg_backend_pid() and (classid, objid, objsubid) = (0, 58831, 1)) then 'held'
      when pg_try_advisory_lock(58831) then 'taken'
      else 'other' end
    """

    case Postgrex.query(Session, sql, []) do
      {:ok, %{rows: [["held"]]}} -> :held
      {:ok, %{rows: [["taken"]]}} -> :taken
      {:ok, _} -> {:error, :another_service_is_calling}
      {:error, _} = error -> error
    end
  end

  defp hash(target), do: :crypto.hash(:sha256, target)
end
