# Both repos run Roost's strict mode: a test that reads a protected table directly says trusted: true.
defmodule Roost.Test.SqliteRepo do
  use Ecto.Repo, otp_app: :roost, adapter: Ecto.Adapters.SQLite3
  use Roost.Strict, enabled: true
end

defmodule Roost.Test.PgRepo do
  use Ecto.Repo, otp_app: :roost, adapter: Ecto.Adapters.Postgres
  use Roost.Strict, enabled: true
end

defmodule Roost.Test.Migration do
  use Ecto.Migration

  def change do
    create table(:reps) do
      add(:tenant_id, :integer)
      add(:name, :string)
      add(:team, :string)
    end

    create table(:tickets) do
      add(:tenant_id, :integer)
      add(:subject, :string)
      add(:status, :string)
      add(:sla_hours, :integer)
      add(:version, :integer)
      add(:internal_notes, :string)
      add(:closed_at, :utc_datetime)
      add(:inserted_at, :utc_datetime)
      add(:rep_id, :integer)
    end

    # The Desk domain: the operations layer, on integer keys.
    create table(:desk_agents) do
      add(:tenant_id, :integer)
      add(:name, :string)
      add(:team, :string)
      add(:active, :boolean)
    end

    create table(:desk_cases) do
      add(:tenant_id, :integer)
      add(:subject, :string)
      add(:status, :string)
      add(:priority, :string)
      add(:code, :string)
      add(:sla_hours, :integer)
      add(:version, :integer)
      add(:notes, :string)
      add(:deleted_at, :utc_datetime)
      add(:closed_at, :utc_datetime)
      add(:due_on, :date)
      add(:agent_id, :integer)
      timestamps(type: :utc_datetime)
    end

    create table(:desk_notes) do
      add(:tenant_id, :integer)
      add(:case_id, :integer)
      add(:actor_id, :integer)
      add(:body, :string)
    end

    # Aggregates over every admitted column type.
    create table(:agg_bins) do
      add(:token, :binary)
      add(:uuid, :uuid)
      add(:stage, :integer)
      add(:tenant_id, :integer)
      add(:name, :string)
    end

    create table(:agg_items) do
      add(:tenant_id, :integer)
      add(:bin_id, :bigint)
      add(:public, :boolean)
      add(:shown, :boolean)
      add(:n, :bigint)
      add(:x, :float)
      add(:d, :decimal)
      add(:day, :date)
      add(:t, :time)
      add(:naive, :naive_datetime)
      add(:at, :utc_datetime)
      add(:naive_us, :naive_datetime_usec)
      add(:at_us, :utc_datetime_usec)
      add(:cost, :integer)
    end

    # The tables the generated rules of the property tests run over: one column per kind.
    create table(:model_groups) do
      add(:tenant_id, :integer)
      add(:name, :string)
      add(:level, :integer)
      add(:open, :boolean)
    end

    create table(:model_parents) do
      add(:tenant_id, :integer)
      add(:group_id, :integer)
      add(:name, :string)
      add(:score, :integer)
      add(:open, :boolean)
    end

    create table(:model_items) do
      add(:tenant_id, :integer)
      add(:parent_id, :integer)
      add(:n, :integer)
      add(:x, :float)
      add(:d, :decimal)
      add(:s, :string)
      add(:b, :boolean)
      add(:st, :string)
      add(:at, :utc_datetime)
      add(:at_us, :utc_datetime_usec)
      add(:naive, :naive_datetime)
      add(:naive_us, :naive_datetime_usec)
      add(:day, :date)
      add(:t, :time)
      add(:secret, :integer)
      add(:pin, :integer)
      add(:mood, :string)
      add(:code, :integer)
      add(:note, :string)
      add(:touched, :utc_datetime)
    end

    create(unique_index(:model_items, [:tenant_id, :code]))

    # For test/conflict_test.exs.
    # For test/masked_type_test.exs.
    create table(:masked_things) do
      add(:shown, :boolean)
      add(:kind, :string)
      add(:label, :string)
      add(:n, :integer)
      add(:x, :float)
      add(:d, :decimal)
      add(:flag, :boolean)
      add(:raw, :binary)
      add(:uuid, :uuid)
      add(:day, :date)
      add(:at, :utc_datetime)
      add(:at_us, :utc_datetime_usec)
      add(:naive, :naive_datetime)
      add(:naive_us, :naive_datetime_usec)
      add(:t, :time)
      add(:t_us, :time_usec)
    end

    create table(:conflict_settings, primary_key: false) do
      add(:id, :uuid, primary_key: true)
      add(:org_id, :integer)
      add(:user_id, :integer)
      add(:label, :string)
      add(:value, :string)
      add(:seen, :integer)
      add(:born, :string)
      timestamps(type: :utc_datetime)
    end

    create(unique_index(:conflict_settings, [:org_id, :user_id, :label]))

    create(
      unique_index(:conflict_settings, [:org_id, :value], where: "value IS NOT NULL", name: "conflict_settings_partial")
    )

    create table(:conflict_counts, primary_key: false) do
      add(:owner_id, :integer, primary_key: true)
      add(:day, :date, primary_key: true)
      add(:n, :integer)
      add(:note, :string)
    end

    create table(:conflict_days, primary_key: false) do
      add(:day, :date, primary_key: true)
      add(:org_id, :integer)
      add(:note, :string)
    end

    # UUID v7 keys, from the schema's id: option.
    create table(:desk_tags, primary_key: false) do
      add(:id, :uuid, primary_key: true)
      add(:tenant_id, :integer)
      add(:name, :string)
    end
  end
end
