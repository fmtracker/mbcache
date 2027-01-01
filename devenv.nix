{
  config,
  pkgs,
  ...
}: {
  languages.elixir.enable = true;

  packages = [pkgs.git pkgs.shellcheck pkgs.typos pkgs.postgresql_17];

  # Development database for `devenv up`. Tests use scripts/with-postgres.sh instead.
  services.postgres = {
    enable = true;
    package = pkgs.postgresql_17;
    listen_addresses = "127.0.0.1";
    initialDatabases = [{name = "mbcache";}];
    initialScript = "CREATE ROLE mbcache SUPERUSER LOGIN;";
  };

  # devenv picks another port when 5432 is taken.
  env.MBCACHE_DATABASE_URL = "postgresql://mbcache@127.0.0.1:${toString config.processes.postgres.ports.main.value}/mbcache";

  # scripts/check.sh is the single gate; `check fast` is its cheap tier.
  scripts.check.exec = ''
    exec "$DEVENV_ROOT/scripts/check.sh" "$@"
  '';

  git-hooks.hooks = {
    convco.enable = true;
    ripsecrets.enable = true;
    typos.enable = true;
    shellcheck = {
      enable = true;
      excludes = ["^\\.envrc$"];
    };
  };
}
