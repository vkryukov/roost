# A column whose mask depends on the row keeps its Ecto type. Maps, embeds and lists are left out: core has no JSON
# library in its tests. It runs against SQLite, and against
# PostgreSQL too when ROOST_PG=1.
defmodule Roost.MaskedTypeTest.Thing do
  use Roost.Schema

  schema "masked_things" do
    field(:shown, :boolean)
    field(:kind, Ecto.Enum, values: [:web, :app])
    field(:label, :string)
    field(:n, :integer)
    field(:x, :float)
    field(:d, :decimal)
    field(:flag, :boolean)
    field(:raw, :binary)
    field(:uuid, Ecto.UUID)
    field(:day, :date)
    field(:at, :utc_datetime)
    field(:at_us, :utc_datetime_usec)
    field(:naive, :naive_datetime)
    field(:naive_us, :naive_datetime_usec)
    field(:t, :time)
    field(:t_us, :time_usec)
  end

  permit :all, true

  for name <- ~w(kind label n x d flag raw uuid day at at_us naive naive_us t t_us)a,
      do: hide(name, unless: shown == true)
end

for {repo, name, tags} <- [
      {Roost.Test.SqliteRepo, Sqlite, []},
      {Roost.Test.PgRepo, Postgres, [postgres: true]}
    ] do
  defmodule Module.concat(Roost.MaskedTypeTest, name) do
    use ExUnit.Case, async: false
    alias Roost.MaskedTypeTest.Thing

    @moduletag tags
    @repo repo
    @scope %{actor: nil, tenant: nil}
    # The SQLite adapter cannot read this type, with or without Roost.
    @unread if(name == Sqlite, do: [:t_us], else: [])
    @values %{
      kind: :web,
      label: "a",
      n: 3,
      x: 1.5,
      d: Decimal.new("2.25"),
      flag: true,
      raw: <<0, 255>>,
      uuid: "6f1f3c1e-5b0e-7c5c-8a53-0d6a4c1f2b3d",
      day: ~D[2026-12-17],
      at: ~U[2026-12-17 12:00:00Z],
      at_us: ~U[2026-12-17 12:00:00.250000Z],
      naive: ~N[2026-12-17 12:00:00],
      naive_us: ~N[2026-12-17 12:00:00.250000],
      t: ~T[12:00:00],
      t_us: ~T[12:00:00.250000]
    }

    setup do
      @repo.delete_all(Thing, trusted: true)
      values = Map.drop(@values, @unread)
      for shown <- [true, false], do: @repo.insert!(struct!(Thing, Map.put(values, :shown, shown)))
      %{values: values}
    end

    test "every type reads as Ecto reads it, and a hidden one as nil", %{values: values} do
      for {how, rows} <- [
            read: Roost.all(@repo, @scope, Thing, order_by: [:id]),
            query: @repo.all(Roost.query(@scope, Thing)) |> Enum.sort_by(& &1.id),
            only: Roost.all(@repo, @scope, Thing, order_by: [:id], only: Map.keys(values))
          ] do
        [shown, hidden] = rows

        for {field, value} <- values do
          assert {how, field, Map.fetch!(shown, field)} == {how, field, value}
          assert {how, field, Map.fetch!(hidden, field)} == {how, field, nil}
        end
      end
    end
  end
end
