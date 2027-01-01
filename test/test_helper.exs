{:ok, _} = Application.ensure_all_started([:bandit, :mint, :postgrex])
ExUnit.start()
