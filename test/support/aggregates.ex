defmodule Roost.Test.Agg.Bin do
  use Roost.Schema, tenant: :tenant_id

  schema "agg_bins" do
    field(:tenant_id, :integer)
    field(:name, :string)
    field(:token, :binary)
    field(:uuid, Ecto.UUID)
    field(:stage, Ecto.Enum, values: [draft: 2, live: 1])
    has_many(:items, Roost.Test.Agg.Item, foreign_key: :bin_id)

    derive :constant, :float, 5 / 2
    derive :adjusted, :integer, sum_n + arg.by, args: [by: [type: :integer, required: true]]
    derive :portion, :float, coalesce(count(items, public) / count(items) * 100, 0)
    derive :per_item, :float, sum(items.n) / count(items)
    derive :inverse, :float, 7 / sum(items.n)
    derive :recommended?, :boolean, avg_x >= 1
    derive :filtered, :float, avg(items.x, public)
    derive :costs, :integer, count_distinct(items.cost)
    derive :shown_costs, :integer, count_distinct(items.cost, shown)
    derive :heavy, :integer, sum(items.heavy)
    derive :light, :integer, sum(items.light)
    derive :sum_n, :integer, sum(items.n)
    derive :max_n, :integer, max(items.n)
    derive :avg_n, :float, avg(items.n)
    derive :public_sum_n, :integer, sum(items.n, public)

    derive :sum_x, :float, sum(items.x)
    derive :avg_x, :float, avg(items.x)
    derive :score, :float, if(actor.role == :admin, do: 0, else: avg(items.x, public == scope.visible))
    derive :min_x, :float, min(items.x)
    derive :max_x, :float, max(items.x)
    derive :sum_d, :decimal, sum(items.d)
    derive :avg_d, :float, avg(items.d)
    derive :min_d, :decimal, min(items.d)
    derive :max_d, :decimal, max(items.d)
    derive :min_n, :integer, min(items.n)
    derive :min_day, :date, min(items.day)
    derive :max_day, :date, max(items.day)
    derive :min_t, :time, min(items.t)
    derive :max_t, :time, max(items.t)
    derive :min_naive, :naive_datetime, min(items.naive)
    derive :max_naive, :naive_datetime, max(items.naive)
    derive :min_at, :utc_datetime, min(items.at)
    derive :max_at, :utc_datetime, max(items.at)
    derive :min_naive_us, :naive_datetime_usec, min(items.naive_us)
    derive :max_naive_us, :naive_datetime_usec, max(items.naive_us)
    derive :min_at_us, :utc_datetime_usec, min(items.at_us)
    derive :max_at_us, :utc_datetime_usec, max(items.at_us)

    derive :sum_cost, :integer, sum(items.cost)
    derive :min_cost, :integer, min(items.cost)
    derive :max_cost, :integer, max(items.cost)
    derive :avg_cost, :float, avg(items.cost)
  end

  permit [:read, :rename], actor.role in [:admin, :user]
  # Inside a rule the aggregate reads every row of the tenant, unmasked.
  permit :popular, portion >= 50 and max_x >= 1
  permit :fill, sum(items.cost) >= 60 and sum(items.cost) < 100
end

defmodule Roost.Test.Agg.Item do
  use Roost.Schema, tenant: :tenant_id

  schema "agg_items" do
    field(:tenant_id, :integer)
    field(:public, :boolean)
    field(:shown, :boolean)
    field(:n, :integer)
    field(:x, :float)
    field(:d, :decimal)
    field(:day, :date)
    field(:t, :time)
    field(:naive, :naive_datetime)
    field(:at, :utc_datetime)
    field(:naive_us, :naive_datetime_usec)
    field(:at_us, :utc_datetime_usec)
    field(:cost, :integer)
    belongs_to(:bin, Roost.Test.Agg.Bin)

    derive :heavy, :integer, if(big?, do: n, else: 0)
    derive :light, :integer, if(big?, do: 0, else: n)
    derive :skipped, :integer, if(true, do: n, else: cost)
    derive :bins, :integer, count_distinct(bin.uuid)
    derive :ratio, :float, n / cost
    derive :half, :float, n / x
    derive :chosen?, :boolean, bin.recommended?
    derive :big?, :boolean, n > 3
  end

  permit :edit, actor.role == :admin
  permit :read, actor.role == :admin
  permit :read, actor.role == :user and public == true
  hide :cost, unless: actor.role == :admin or shown == true
  hide :d, unless: actor.role == :admin
end

# The same rows seen through schemas that support plain reads but have no single ID.
defmodule Roost.Test.Agg.Keyless do
  use Roost.Schema, tenant: :tenant_id
  @primary_key false
  schema "agg_items" do
    field(:n, :integer)
  end

  permit :all, true
end

defmodule Roost.Test.Agg.Pair do
  use Roost.Schema, tenant: :tenant_id
  @primary_key false
  schema "agg_items" do
    field(:n, :integer, primary_key: true)
    field(:cost, :integer, primary_key: true)
  end

  permit :all, true
end
