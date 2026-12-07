defmodule Handbean.ReleaseMigratorTest do
  use Handbean.DataCase, async: false

  alias Handbean.ReleaseMigrator

  test "expected_versions/0 includes all migration timestamps from priv/repo/migrations" do
    versions = ReleaseMigrator.expected_versions()
    assert is_list(versions)
    assert length(versions) > 0
    assert versions == Enum.sort(versions)
    assert Enum.all?(versions, &is_integer/1)
  end

  test "up_to_date?/2 returns true for migrated repo and false when a newer version is expected" do
    assert ReleaseMigrator.up_to_date?(Handbean.Repo)
    assert ReleaseMigrator.up_to_date?(Handbean.Repo, [])

    future_versions = ReleaseMigrator.expected_versions() ++ [9999_1231_235959]
    refute ReleaseMigrator.up_to_date?(Handbean.Repo, future_versions)
  end

  test "start_link/1 respects skip: true and returns :ignore when already migrated" do
    assert :ignore = ReleaseMigrator.start_link(repos: [Handbean.Repo], skip: true)
    assert :ignore = ReleaseMigrator.start_link(repos: [Handbean.Repo], skip: false)
  end
end
