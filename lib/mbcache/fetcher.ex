defmodule Mbcache.Fetcher do
  @moduledoc """
  The one queue of calls to MusicBrainz. Each fetch runs in a process of its own, one after another,
  so that its memory is given back at once.
  """
  use GenServer
  require Logger

  alias Mbcache.{Counts, Store, Upstream}

  @max_redirects 3
  # Calls for one answer while MusicBrainz is busy, which it often is for everyone at once.
  @max_tries 5
  @report_every 60_000

  def start_link(config), do: GenServer.start_link(__MODULE__, config, name: __MODULE__)

  @doc """
  Waits for MusicBrainz to answer with `{:ok, status, body}`. Clients with the same target share one
  call. Without an answer it is `:failed`, `:full` or, when `timeout` is over, `:pending`.
  """
  def fetch(wanted, timeout) do
    GenServer.call(__MODULE__, {:fetch, wanted}, timeout)
  catch
    :exit, _ -> :pending
  end

  @doc "Asks again for an expired answer, unless the queue is busy."
  def refresh(wanted), do: GenServer.cast(__MODULE__, {:refresh, wanted})

  @impl true
  def init(config) do
    # A fetch that crashes is a failed one. The link still ends it when this process is gone.
    Process.flag(:trap_exit, true)
    Counts.put(config.counts, :waiting, 0)
    Process.send_after(self(), :report, @report_every)

    {:ok,
     %{
       config: config,
       misses: :queue.new(),
       refreshes: :queue.new(),
       # Who waits for each target that is queued or running.
       clients: %{},
       # The task and its target.
       running: nil,
       last_call: now(),
       failures: 0,
       last_failure: nil
     }}
  end

  @impl true
  def handle_call({:fetch, wanted}, from, state) do
    case join(state, wanted, :misses, state.config.queue_size) do
      {:ok, state} ->
        state = update_in(state.clients[wanted.target], &[from | &1])
        {:noreply, start_next(state)}

      :full ->
        {:reply, :full, state}
    end
  end

  @impl true
  def handle_cast({:refresh, wanted}, state) do
    # Half the queue stays free for answers that nobody has yet.
    case join(state, wanted, :refreshes, max(1, div(state.config.queue_size, 2))) do
      {:ok, state} -> {:noreply, start_next(state)}
      :full -> {:noreply, state}
    end
  end

  @impl true
  def handle_info({ref, {reply, last_call}}, %{running: {%{ref: ref}, _}} = state) do
    Process.demonitor(ref, [:flush])
    finish(%{state | last_call: last_call}, reply)
  end

  def handle_info({:DOWN, ref, _, _, _}, %{running: {%{ref: ref}, _}} = state),
    do: finish(%{state | last_call: now()}, {:error, :crashed})

  def handle_info(:report, state) do
    Process.send_after(self(), :report, @report_every)
    {:noreply, report(state)}
  end

  # The end of a task, which was told in another way.
  def handle_info({:EXIT, _, _}, state), do: {:noreply, state}

  defp join(state, wanted, list, limit) do
    cond do
      is_map_key(state.clients, wanted.target) ->
        {:ok, state}

      :queue.len(state.misses) + :queue.len(state.refreshes) >= limit ->
        :full

      true ->
        state = Map.update!(state, list, &:queue.in(wanted, &1))
        {:ok, put_in(state.clients[wanted.target], [])}
    end
  end

  defp start_next(%{running: nil} = state) do
    with {:empty, _} <- :queue.out(state.misses),
         {:empty, _} <- :queue.out(state.refreshes) do
      count(state)
    else
      {{:value, wanted}, rest} ->
        list = if :queue.is_empty(state.misses), do: :refreshes, else: :misses
        %{config: config, last_call: last_call} = state
        task = Task.async(fn -> run(wanted, config, last_call) end)
        count(%{Map.put(state, list, rest) | running: {task, wanted.target}})
    end
  end

  defp start_next(state), do: count(state)

  defp count(state) do
    waiting = :queue.len(state.misses) + :queue.len(state.refreshes)
    Counts.put(state.config.counts, :waiting, waiting)
    state
  end

  defp finish(%{running: {_, target}} = state, reply) do
    {clients, others} = Map.pop!(state.clients, target)
    for client <- clients, do: GenServer.reply(client, public(reply))
    state = start_next(failed(%{state | clients: others, running: nil}, reply))
    # Hibernating lets go of the answer, which can be large.
    {:noreply, state, :hibernate}
  end

  defp public({:error, _}), do: :failed
  defp public(answer), do: answer

  defp failed(state, {:error, error}),
    do: %{state | failures: state.failures + 1, last_failure: error}

  defp failed(state, _), do: state

  # In the process of the fetch, from here.

  defp run(wanted, config, last_call) do
    # Another fetch may have stored it after the client looked.
    case Store.get(wanted.target) do
      {:ok, {status, body, _} = entry} ->
        if fresh?(config, wanted, entry),
          do: {{:ok, status, body}, last_call},
          else: ask(wanted.target, wanted, config, last_call, 0, 1)

      {:ok, nil} ->
        ask(wanted.target, wanted, config, last_call, 0, 1)

      error ->
        {error, last_call}
    end
  end

  defp ask(target, wanted, config, last_call, redirects, tries) do
    with {:ok, last_call} <- wait_for_turn(config, last_call) do
      reply = Upstream.get(target, config)
      # Counted from its end, because only then has MusicBrainz surely received it.
      last_call = max(last_call, now())

      case reply do
        {:error, :busy} when tries < @max_tries ->
          ask(target, wanted, config, last_call, redirects, tries + 1)

        {:moved, _} when redirects == @max_redirects ->
          {{:error, :too_many_redirects}, last_call}

        {:moved, other} ->
          ask(other, wanted, config, last_call, redirects + 1, tries)

        {:ok, status, body} when status in [200, 404] ->
          # The clients get the answer even when it cannot be stored.
          with {:error, error} <- Store.put(wanted.target, status, body),
               do: Logger.warning("could not store an answer: #{name(error)}")

          {reply, last_call}

        # A refusal is not stored: it says nothing about MusicBrainz's data.
        _ ->
          {reply, last_call}
      end
    end
  end

  defp wait_for_turn(config, last_call) do
    Process.sleep(max(last_call + config.min_interval - now(), 0))

    case Store.lock() do
      :held -> {:ok, last_call}
      # Whoever had the lock before may have called a moment ago.
      :taken -> wait_for_turn(config, now())
      error -> {error, last_call}
    end
  end

  def fresh?(config, wanted, {status, _, age}) do
    ttl =
      case {status, wanted.kind} do
        {404, _} -> config.not_found_ttl
        {_, :entry} -> config.entry_ttl
        {_, :search} -> config.search_ttl
      end

    age < ttl
  end

  # One line a minute, when there is something to say. It never names what was asked.
  defp report(state) do
    counts = state.config.counts
    [hits, stale, misses] = for name <- [:hits, :stale, :misses], do: Counts.take(counts, name)

    if hits + stale + misses + state.failures > 0 do
      Logger.info(
        "hits #{hits}, expired #{stale}, misses #{misses}, " <>
          "fetches without an answer #{state.failures}, queue #{Counts.get(counts, :waiting)}"
      )
    end

    if state.last_failure,
      do: Logger.warning("the last fetch without an answer: #{name(state.last_failure)}")

    %{state | failures: 0, last_failure: nil}
  end

  @doc "What went wrong, without what was asked."
  def name(%Postgrex.Error{postgres: %{code: code}}), do: inspect(code)
  def name(%module{reason: reason}) when is_atom(reason), do: "#{inspect(module)} #{reason}"
  def name(%module{}), do: inspect(module)
  def name(error), do: inspect(error)

  defp now, do: System.monotonic_time(:millisecond)
end
