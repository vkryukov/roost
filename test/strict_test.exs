# Which schemas strict mode protects, and the one-line switch. Database behaviour is in domain_test.
defmodule Roost.StrictTest.Ruled do
  use Roost.Schema

  schema "strict_ruled" do
    field(:public, :boolean)
  end

  permit :read, expr(public)
end

defmodule Roost.StrictTest.Tenanted do
  use Roost.Schema, tenant: :tenant_id

  schema "strict_tenanted" do
    field(:name, :string)
  end
end

defmodule Roost.StrictTest.Masked do
  use Roost.Schema

  schema "strict_masked" do
    field(:public, :boolean)
    field(:secret, :string)
  end

  hide :secret, unless: expr(public)
end

defmodule Roost.StrictTest.Plain do
  use Roost.Schema

  schema "strict_plain" do
    field(:name, :string)
  end
end

defmodule Roost.StrictTest.OffRepo do
  use Ecto.Repo, otp_app: :roost, adapter: Ecto.Adapters.SQLite3
  use Roost.Strict, enabled: false
end

defmodule Roost.StrictTest do
  use ExUnit.Case, async: true
  import Ecto.Query
  alias Roost.StrictTest.{Masked, OffRepo, Plain, Ruled, Tenanted}

  test "a rule, a tenant or a mask protects a schema; none of them does not" do
    for schema <- [Ruled, Tenanted, Masked] do
      assert_raise ArgumentError, ~r/strict mode: #{inspect(schema)}/, fn ->
        Roost.Strict.check!(from(x in schema), [])
      end

      assert %Ecto.Query{} = Roost.Strict.check!(from(x in schema), trusted: true)
    end

    assert %Ecto.Query{} = Roost.Strict.check!(from(x in Plain), [])
  end

  test "a join to a protected schema raises, also through a subquery" do
    assert_raise ArgumentError, ~r/Ruled/, fn ->
      Roost.Strict.check!(from(p in Plain, join: r in Ruled, on: r.id == p.id), [])
    end

    assert_raise ArgumentError, ~r/Tenanted/, fn ->
      Roost.Strict.check!(from(p in subquery(from(t in Tenanted))), [])
    end
  end

  test "enabled: false defines no check" do
    assert {%Ecto.Query{}, []} = OffRepo.prepare_query(:all, from(x in Ruled), [])
  end

  test "use Roost.Strict without enabled: fails compilation" do
    assert_raise ArgumentError, ~r/needs enabled:/, fn ->
      Code.compile_string("""
      defmodule Roost.StrictTest.NoSwitch do
        use Ecto.Repo, otp_app: :roost, adapter: Ecto.Adapters.SQLite3
        use Roost.Strict
      end
      """)
    end
  end
end
