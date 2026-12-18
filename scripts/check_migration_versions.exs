ExUnit.start()

defmodule MigrationVersionsTest do
  use ExUnit.Case

  test "PostgreSQL and ClickHouse each have unique versions" do
    assert duplicates(migrations("priv/repo/migrations")) == %{}
    assert duplicates(migrations("priv/clickhouse_repo/migrations")) == %{}
  end

  test "versions are numeric and independent of file names" do
    assert duplicates(~w(a/007_first.exs b/7_second.exs 8_other.exs helper.exs)) ==
             %{7 => ~w(a/007_first.exs b/7_second.exs)}
  end

  defp migrations(dir) do
    files = Path.wildcard("#{dir}/**/*.exs")
    assert files != [], "Missing migrations in #{dir}"
    files
  end

  # Match Ecto's filename parsing before it skips already applied versions.
  defp duplicates(paths) do
    entries =
      for path <- paths,
          {version, "_" <> _} <- [Integer.parse(Path.basename(path, ".exs"))],
          do: {version, path}

    entries
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.filter(fn {_, files} -> length(files) > 1 end)
  end
end
