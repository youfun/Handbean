defmodule Handbean.ReleaseMigrator do
  @moduledoc """
  Fast-path startup migrator for OTP releases.

  Compiles the expected migration version set from `priv/repo/migrations/*.exs`
  so warm startups verify schema currency with a single SQLite query (~0.2 ms)
  instead of scanning, compiling, and locking via `Ecto.Migrator` (~30 ms).
  Falls back to `Ecto.Migrator.run/4` whenever any migration is pending or the
  `schema_migrations` table does not yet exist.
  """

  require Logger

  @migrations_dir Path.expand("../../priv/repo/migrations", __DIR__)
  @migration_files @migrations_dir |> Path.join("*.exs") |> Path.wildcard() |> Enum.sort()

  for file <- @migration_files do
    @external_resource file
  end

  @expected_versions @migration_files
                     |> Enum.flat_map(fn file ->
                       case Integer.parse(Path.basename(file)) do
                         {version, "_" <> _} -> [version]
                         _ -> []
                       end
                     end)
                     |> Enum.sort()

  @migrations_hash :erlang.phash2(@migration_files)

  @doc false
  def __mix_recompile__? do
    current = @migrations_dir |> Path.join("*.exs") |> Path.wildcard() |> Enum.sort()
    :erlang.phash2(current) != @migrations_hash
  end

  @doc "Migration versions compiled into this build."
  @spec expected_versions() :: [integer()]
  def expected_versions, do: @expected_versions

  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      restart: :temporary
    }
  end

  @spec start_link(keyword()) :: :ignore
  def start_link(opts) do
    unless Keyword.get(opts, :skip, false) do
      repos = Keyword.fetch!(opts, :repos)
      Enum.each(repos, &migrate_if_needed/1)
    end

    :ignore
  end

  @doc "Run pending migrations for `repo`, skipping `Ecto.Migrator` when already current."
  @spec migrate_if_needed(module(), [integer()]) :: :ok
  def migrate_if_needed(repo, expected \\ @expected_versions) do
    if up_to_date?(repo, expected) do
      Logger.debug("[ReleaseMigrator] Migrations already up")
      :ok
    else
      path = Ecto.Migrator.migrations_path(repo)
      Ecto.Migrator.run(repo, path, :up, all: true)
      :ok
    end
  end

  @doc "Return true when `repo`'s `schema_migrations` contains every expected version."
  @spec up_to_date?(module(), [integer()]) :: boolean()
  def up_to_date?(repo, expected \\ @expected_versions)

  def up_to_date?(_repo, []), do: true

  def up_to_date?(repo, expected) when is_list(expected) do
    case repo.query("SELECT version FROM schema_migrations", [], log: false) do
      {:ok, %{rows: rows}} ->
        applied = MapSet.new(rows, fn [version] -> version end)
        Enum.all?(expected, &MapSet.member?(applied, &1))

      {:error, _reason} ->
        false
    end
  rescue
    _error -> false
  end
end
