defmodule Mbcache.MixProject do
  use Mix.Project

  def project do
    [
      app: :mbcache,
      version: "0.1.0",
      elixir: "~> 1.18",
      elixirc_paths: if(Mix.env() == :test, do: ["lib", "test/support"], else: ["lib"]),
      start_permanent: Mix.env() == :prod,
      deps: [{:bandit, "~> 1.16"}, {:mint, "~> 1.12"}, {:postgrex, "~> 0.23"}],
      releases: [mbcache: [include_executables_for: [:unix]]]
    ]
  end

  def application do
    # Each test starts the service itself, with its own database.
    start = if Mix.env() == :test, do: [], else: [mod: {Mbcache.Application, []}]
    [extra_applications: [:logger, :ssl]] ++ start
  end
end
