defmodule Mbcache.Counts do
  @moduledoc "Numbers that every client changes, without a process between them."

  @places %{hits: 1, stale: 2, misses: 3, waiting: 4}

  def new, do: :atomics.new(map_size(@places), signed: false)

  def add(counts, name), do: :atomics.add(counts, @places[name], 1)
  def put(counts, name, value), do: :atomics.put(counts, @places[name], value)
  def get(counts, name), do: :atomics.get(counts, @places[name])
  @doc "The number, which starts again at zero."
  def take(counts, name), do: :atomics.exchange(counts, @places[name], 0)
end
