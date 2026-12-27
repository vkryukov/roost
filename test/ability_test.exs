# ability: - several writes checked against one named rule, and the check that the names in rules
# are names operations have. Runtime tests run against SQLite, and PostgreSQL with ROOST_PG=1.

defmodule Roost.AbilityTest.Case do
  use Roost.Schema, tenant: :tenant_id

  schema "desk_cases" do
    field(:subject, :string)
    field(:priority, Ecto.Enum, values: [:low, :normal, :high, :urgent], default: :normal)
    field(:version, :integer, default: 1)
    field(:agent_id, :integer)
    timestamps()
  end

  permit :read, actor.role != :passer
  permit :triage, actor.role == :triager
  permit :close, actor.role == :triager
  # A second audience: more rows than :read gives it, and fewer columns.
  permit :overhear, actor.role == :passer or priority == :urgent
  hide :subject, unless: actor.role != :passer
end

for {repo, name, tags} <- [
      {Roost.Test.SqliteRepo, Sqlite, []},
      {Roost.Test.PgRepo, Postgres, [postgres: true]}
    ] do
  defmodule Module.concat(Roost.AbilityTest.Domain, name) do
    use Roost.Domain, repo: repo
    alias Roost.AbilityTest.Case

    update :bump, Case, ability: :triage, where: priority != :urgent, set: [version: version + 1]

    defoperation escalate(_scope, t, _args), on: Case, ability: :triage, allow: true, returns: Case do
      Roost.update(t, set: [priority: :urgent])
    end

    # Without ability: the write is checked against the rule named after it.
    update :close, Case, set: [version: version + 10]

    read :cases, Case
    read :quiet_cases, Case, ability: :overhear, order_by: [:id]
    read :quiet_case, Case, by: :id, ability: :overhear
  end

  defmodule Module.concat(Roost.AbilityTest, name) do
    use ExUnit.Case, async: false
    alias Roost.AbilityTest.Case

    @moduletag tags
    @repo repo
    @domain Module.concat(Roost.AbilityTest.Domain, name)

    setup do
      seed = Roost.Test.DeskSeed.seed(@repo)
      triager = %{actor: %{id: 1, role: :triager}, tenant: 1}
      other = %{actor: %{id: 2, role: :other}, tenant: 1}
      row = @repo.get!(Case, seed.c1.id, trusted: true)
      urgent = @repo.get!(Case, seed.c4.id, trusted: true)
      %{triager: triager, other: other, row: row, urgent: urgent}
    end

    test "two operations sharing an ability are both allowed by its permit", c do
      assert {:ok, %Case{version: 2}} = @domain.bump(c.triager, c.row)
      assert {:ok, %Case{priority: :urgent}} = @domain.escalate(c.triager, c.row)
      assert {:ok, %Case{version: 12}} = @domain.close(c.triager, c.row)
    end

    test "and both denied without it", c do
      assert @domain.bump(c.other, c.row) == {:error, :not_allowed}
      assert @domain.escalate(c.other, c.row) == {:error, :not_allowed}
      assert @domain.close(c.other, c.row) == {:error, :not_allowed}
      assert @repo.get!(Case, c.row.id, trusted: true).version == 1
    end

    test "can? and load: [can:] stay keyed by operation, with each operation's own where:", c do
      urgent = c.urgent
      assert @domain.can?(c.triager, :bump, c.row)
      refute @domain.can?(c.triager, :bump, urgent)
      assert @domain.can?(c.triager, :escalate, urgent)
      refute @domain.can?(c.other, :escalate, c.row)

      [loaded] = @domain.load(c.triager, [urgent], can: [:bump, :escalate, :close])
      assert loaded.can == %{bump: false, escalate: true, close: true}
    end

    test "a read under an ability of its own answers to that rule and not to :read", c do
      passer = %{actor: %{id: 3, role: :passer}, tenant: 1}
      assert @domain.cases(passer) == []
      assert [%{subject: nil} | _] = heard = @domain.quiet_cases(passer)
      assert length(heard) == length(@domain.cases(c.other))
      assert {:ok, %Case{}} = @domain.quiet_case(passer, c.row.id)

      # And :read alone does not open it.
      assert Enum.map(@domain.quiet_cases(c.other), & &1.id) == [c.urgent.id]
      assert @domain.quiet_case(c.other, c.row.id) == {:error, :not_found}
      assert @domain.quiet_case(c.other, c.row.id, only: :id) == {:error, :not_found}

      # It loads what it needs itself: load/3 reads the row again, under :read, and finds nothing.
      assert [%{can: %{bump: false}} | _] = @domain.quiet_cases(passer, load: [can: [:bump]])
      assert @domain.load(passer, [hd(heard)], can: [:bump]) == [hd(heard)]

      # A forbid, the tenant and pages hold as in any read.
      assert @domain.quiet_cases(%{passer | tenant: 99}) == []
      assert %Roost.Page{entries: [_], more?: true} = @domain.quiet_cases(passer, page: [limit: 1])
    end

    test "a caller's options cannot choose the rule", c do
      assert_raise ArgumentError, ~r/ability/, fn -> @domain.cases(c.other, ability: :overhear) end
      assert_raise ArgumentError, ~r/ability/, fn -> @domain.cases(c.other, page: [limit: 1], ability: :overhear) end
      assert_raise ArgumentError, ~r/ability/, fn -> @domain.quiet_case(c.other, c.row.id, ability: :read) end
    end

    test "the manifest gives each operation its ability" do
      m = Roost.manifest(@domain)
      assert Roost.Manifest.operation(m, :bump).ability == :triage
      assert Roost.Manifest.operation(m, :escalate).ability == :triage
      assert Roost.Manifest.operation(m, :close).ability == :close
      assert Roost.Manifest.operation(m, :cases).ability == :read
      assert Roost.Manifest.operation(m, :quiet_cases).ability == :overhear
    end
  end
end

# Fixtures for Roost.Rules.check/2: a typo in a permit, its fix, and a schema two domains share.
defmodule Roost.AbilityTest.Typo do
  use Roost.Schema

  schema "desk_cases" do
    field(:version, :integer)
  end

  permit :read, true
  permit :all, actor.role == :admin
  permit :close_tickt, actor.role == :rep
end

defmodule Roost.AbilityTest.Fixed do
  use Roost.Schema

  schema "desk_cases" do
    field(:version, :integer)
  end

  permit :read, true
  permit :all, actor.role == :admin
  permit :close_ticket, actor.role == :rep
end

defmodule Roost.AbilityTest.TypoDomain do
  use Roost.Domain, repo: Roost.Test.SqliteRepo
  update :close_ticket, Roost.AbilityTest.Typo, set: [version: 2]
end

defmodule Roost.AbilityTest.FixedDomain do
  use Roost.Domain, repo: Roost.Test.SqliteRepo
  update :close_ticket, Roost.AbilityTest.Fixed, set: [version: 2]
end

defmodule Roost.AbilityTest.Shared do
  use Roost.Schema

  schema "desk_cases" do
    field(:version, :integer)
  end

  permit :read, true
  permit [:first, :second], actor.role == :admin
end

defmodule Roost.AbilityTest.First do
  use Roost.Domain, repo: Roost.Test.SqliteRepo
  update :first, Roost.AbilityTest.Shared, set: [version: 1]
end

defmodule Roost.AbilityTest.Second do
  use Roost.Domain, repo: Roost.Test.SqliteRepo
  update :bump, Roost.AbilityTest.Shared, ability: :second, set: [version: 2]
end

defmodule Roost.AbilityTest.Check do
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO
  alias Roost.AbilityTest.{First, FixedDomain, Second, Shared, Typo, TypoDomain}

  test "a misspelled ability is one finding naming the schema and the ability" do
    assert [%{finding: :unknown_ability, schema: Typo, ability: :close_tickt, rule: :permit} = f] =
             Roost.Rules.check([TypoDomain])

    assert Roost.Rules.describe(f) =~ "Roost.AbilityTest.Typo: permit names :close_tickt"
    assert Roost.Rules.check([FixedDomain]) == []
  end

  test "a read that names an ability no permit gives is a finding" do
    source = """
    defmodule Roost.AbilityTest.Unheard do
      use Roost.Domain, repo: Roost.Test.SqliteRepo
      read :shared, Roost.AbilityTest.Shared
      read :heard, Roost.AbilityTest.Shared, ability: :overhear
    end
    """

    warning = capture_io(:stderr, fn -> Code.compile_string(source) end)
    assert warning =~ "heard: no permit in Roost.AbilityTest.Shared names it, so no one can read a row"
    refute warning =~ "shared:"

    findings = Roost.Rules.check([Roost.AbilityTest.Unheard, First, Second])
    assert [%{finding: :unpermitted, operation: :heard, ability: :overhear}] = findings
  end

  test "extra: names abilities used only through kernel calls" do
    assert Roost.Rules.check([TypoDomain], extra: [:close_tickt]) == []
  end

  test "the Mix task raises on a finding and is quiet when clean" do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)

    error =
      assert_raise Mix.Error, fn -> Mix.Tasks.Roost.Rules.run(["--check", "Roost.AbilityTest.TypoDomain"]) end

    assert error.message =~ ":close_tickt"

    Mix.Tasks.Roost.Rules.run(["--check", "Roost.AbilityTest.FixedDomain"])
    assert_received {:mix_shell, :info, ["roost.rules --check: 1 domain(s), no findings"]}

    Mix.Tasks.Roost.Rules.run(["--check", "Roost.AbilityTest.TypoDomain", "--extra", "close_tickt"])
    assert_received {:mix_shell, :info, ["roost.rules --check: 1 domain(s), no findings"]}
  end

  test "an ability only a second domain has is reported only when that domain is left out" do
    assert Roost.Rules.check([First, Second]) == []

    assert Roost.Rules.check([First]) == [
             %{finding: :unknown_ability, schema: Shared, ability: :second, rule: :permit}
           ]
  end

  test "a write no permit names is a finding" do
    source = """
    defmodule Roost.AbilityTest.Unpermitted do
      use Roost.Domain, repo: Roost.Test.SqliteRepo
      update :nobody, Roost.AbilityTest.Shared, set: [version: 3]
    end
    """

    warning = capture_io(:stderr, fn -> Code.compile_string(source) end)
    assert warning =~ "nobody: no permit in Roost.AbilityTest.Shared names it"

    findings = Roost.Rules.check([Roost.AbilityTest.Unpermitted, First, Second])
    assert [%{finding: :unpermitted, operation: :nobody, ability: :nobody}] = findings
  end

  test "permit :all names every write" do
    source = """
    defmodule Roost.AbilityTest.AllPermitted do
      use Roost.Domain, repo: Roost.Test.SqliteRepo
      update :anything, Roost.AbilityTest.Fixed, set: [version: 3]
    end
    """

    assert capture_io(:stderr, fn -> Code.compile_string(source) end) == ""
  end
end

defmodule Roost.AbilityTest.Compile do
  use ExUnit.Case, async: false

  defmodule Named do
    use Roost.Schema

    schema "desk_cases" do
      field(:version, :integer)
    end

    permit :read, true
    permit [:triage, :bump], true
  end

  defmodule Forbidden do
    use Roost.Schema

    schema "desk_cases" do
      field(:version, :integer)
    end

    permit [:read, :triage], true
    forbid :bump, version > 3
  end

  # @after_verify runs in the compiler's checker, which takes the compiling process down.
  defp after_verify_error(body) do
    source = """
    defmodule Roost.AbilityTest.Bad#{System.unique_integer([:positive])} do
      use Roost.Domain, repo: Roost.Test.SqliteRepo
      #{body}
    end
    """

    {pid, ref} = spawn_monitor(fn -> Code.compile_string(source) end)
    assert_receive {:DOWN, ^ref, :process, ^pid, {%ArgumentError{message: message}, _}}, 5_000
    message
  end

  test "a forbid naming an operation whose ability is another fails compilation" do
    message = after_verify_error("update :bump, #{inspect(Forbidden)}, ability: :triage, set: [version: 1]")
    assert message =~ "its ability is :triage"
    assert message =~ "forbid [:bump]"
  end

  test "a permit naming the operation, not its ability, fails compilation too" do
    message = after_verify_error("update :bump, #{inspect(Named)}, ability: :triage, set: [version: 1]")
    assert message =~ "its ability is :triage"
    assert message =~ "permit [:triage, :bump]"
  end

  test "a rule naming the operation fails even when another operation has that name as its ability" do
    message =
      after_verify_error("""
      update :bump, #{inspect(Named)}, ability: :triage, set: [version: 1]
      update :other, #{inspect(Named)}, ability: :bump, set: [version: 2]
      """)

    assert message =~ "its ability is :triage"
  end

  for {kind, declaration} <- [
        update: "update :read, Roost.Test.Desk.Agent, accept: [:name]",
        create: "create :all, Roost.Test.Desk.Agent, accept: [:name]",
        delete: "delete :read, Roost.Test.Desk.Agent",
        transition: "transition :all, Roost.Test.Desk.Case, :status, from: :open, to: :closed",
        custom: "defoperation read(_scope, _target, _args), on: Roost.Test.Desk.Agent, allow: true, do: {:ok, :ok}"
      ] do
    test "#{kind} cannot inherit a reserved ability from its name" do
      assert Roost.Test.CompileError.domain(unquote(declaration)) =~ ~r/ability: :(read|all) is reserved/
    end
  end

  test "a kernel write also refuses a reserved ability before asking the Repo" do
    for ability <- [:read, :all] do
      assert_raise ArgumentError, ~r/is reserved/, fn ->
        Roost.update(nil, %{}, Named, ability, 1, set: [version: 1])
      end

      assert_raise ArgumentError, ~r/is reserved/, fn -> Roost.insert(nil, %{}, Named, ability, nil) end
      assert_raise ArgumentError, ~r/is reserved/, fn -> Roost.delete(nil, %{}, Named, ability, 1) end
    end
  end

  test "ability: :read and :all are refused, and so is ability: on a body-only operation" do
    for {body, message} <- [
          {"update :f, #{inspect(Named)}, ability: :read, set: [version: 1]", ~r/ability: :read is reserved/},
          {"create :f, #{inspect(Named)}, ability: :all", ~r/ability: :all is reserved/},
          {"update :f, #{inspect(Named)}, ability: \"x\", set: [version: 1]", ~r/ability: expects an atom/},
          {"read :f, #{inspect(Named)}, ability: :read", ~r/ability: :read is reserved/},
          {"defoperation f(_scope, _args), allow: true, ability: :triage do {:ok, 1} end",
           ~r/unknown options \[:ability\]/}
        ] do
      assert_raise ArgumentError, message, fn ->
        Code.compile_string("""
        defmodule Roost.AbilityTest.Refused#{System.unique_integer([:positive])} do
          use Roost.Domain, repo: Roost.Test.SqliteRepo
          #{body}
        end
        """)
      end
    end
  end
end
