# Facts of a scope that are asked for when a rule or a gate first reads them, and once in a call.
defmodule Roost.ScopeFactsTest.Caller do
  use Roost.Scope, required: [:region]
  defstruct [:actor, :tenant, :now, internal?: false, answers: %{}]

  fact active?(scope), do: find(scope, :active?)
  fact person?(scope), do: scope.actor == :ann and active?(scope)
  fact level(scope), do: find(scope, :level)
  fact region(scope), do: find(scope, :region)
  fact circular?(%{actor: actor} = scope), do: actor == nil or circular?(scope)

  defp find(scope, name) do
    send(self(), {:asked, name})
    with fun when is_function(fun, 0) <- Map.get(scope.answers, name), do: fun.()
  end
end

defmodule Roost.ScopeFactsTest.Note do
  use Roost.Schema

  schema "desk_cases" do
    field(:subject, :string)
    field(:version, :integer, default: 1)
    field(:tenant_id, :integer, default: 1)
    has_many(:others, Roost.ScopeFactsTest.Note, foreign_key: :id)
    timestamps()

    predicate :known?, scope.active? and version > 0
    derive :weight, :integer, version + scope.level
  end

  permit [:read, :touch, :add], scope.active? and version > 0
  permit :low, version <= scope.level
  # Written first, and still not asked for when the second settles it.
  permit :late, exists(others, known?)
  permit :late, scope.internal? or subject == "open"
  permit :parent_fact, exists(others, parent(known?))
  permit :input_fact, sum(others.weight) > 1
  permit :regional, scope.region == "north"
  permit :all, scope.internal?
  hide :subject, unless: scope.internal? or scope.active? or scope.person?
end

defmodule Roost.ScopeFactsTest.Draft do
  use Roost.Schema

  schema "desk_cases" do
    field(:version, :integer)
    field(:notes, :string)
    timestamps()
  end

  permit :save, version >= 0
  permit :read, version > 0
  hide :notes, unless: version <= scope.level
end

for {repo, name, tags} <- [
      {Roost.Test.SqliteRepo, Sqlite, []},
      {Roost.Test.PgRepo, Postgres, [postgres: true]}
    ] do
  defmodule Module.concat(Roost.ScopeFactsTest.Domain, name) do
    use Roost.Domain, repo: repo
    alias Roost.ScopeFactsTest.{Caller, Note}

    read :notes, Note
    read :note, Note, by: :id
    read :low, Note, ability: :low
    read :late, Note, ability: :late
    read :parent_fact, Note, ability: :parent_fact
    read :input_fact, Note, ability: :input_fact
    read :regional, Note, ability: :regional
    create :add, Note, accept: [:subject]
    create :save, Roost.ScopeFactsTest.Draft, accept: [:version, :notes]
    update :touch, Note, set: [version: version + 1]

    defoperation open_to_all(_scope, _args), allow: true, returns: :ok, do: {:ok, :ok}
    defoperation for_people(_scope, _args), allow: scope.person?, returns: :ok, do: {:ok, :ok}
    defoperation for_either(_scope, _args), allow: scope.internal? or scope.person?, returns: :ok, do: {:ok, :ok}
    defoperation by_level(_scope, _args), allow: scope.level, returns: :ok, do: {:ok, :ok}

    defoperation many(scope, args), allow: scope.person?, args: [id: :integer], returns: :boolean do
      with {:ok, _} <- touch(scope, args.id), {:ok, _} <- note(scope, args.id), do: {:ok, Caller.active?(scope)}
    end
  end

  defmodule Module.concat(Roost.ScopeFactsTest, name) do
    use ExUnit.Case, async: false
    alias Roost.ScopeFactsTest.{Caller, Note}

    @moduletag tags
    @repo repo
    @domain Module.concat(Roost.ScopeFactsTest.Domain, name)

    setup do
      Roost.Test.DeskSeed.seed(@repo)
      @repo.delete_all(Note, trusted: true)
      %{id: @repo.insert!(%Note{subject: "a"}).id}
    end

    defp ann(answers \\ []), do: %Caller{actor: :ann, answers: Map.merge(%{active?: true}, Map.new(answers))}

    defp asked do
      receive do
        {:asked, name} -> [name | asked()]
      after
        0 -> []
      end
    end

    test "nothing is asked that no rule or gate reads" do
      assert {:ok, :ok} = @domain.open_to_all(ann(), %{})
      assert asked() == []

      # Who is asking settles it before the fact is reached.
      server = %{ann() | internal?: true}
      assert {:ok, :ok} = @domain.for_either(server, %{})
      assert [%Note{subject: "a"}] = @domain.notes(server)
      assert {:ok, %Note{}} = @domain.add(server, %{subject: "b"})
      assert asked() == []

      assert {:error, :not_allowed} = @domain.for_people(%{ann() | actor: :bob}, %{})
      assert asked() == []

      # If a create is already refused, the read rule has no result to check.
      note = Ecto.Changeset.change(%Note{subject: "outside the region"})
      assert {:error, :not_allowed} = Roost.insert(@repo, ann(region: "south"), Note, :regional, note)
      assert asked() == [:region]
    end

    test "a checked create asks for a mask fact only for a row it can show" do
      save = fn version -> @domain.save(ann(level: 1), version: version, notes: "draft") end
      assert {:error, :not_allowed} = save.(-1)
      assert {:ok, %Roost.NotVisible{}} = save.(0)
      assert asked() == []
      assert {:ok, %{notes: "draft"}} = save.(1)
      assert asked() == [:level]
      assert {:ok, %{notes: nil}} = save.(2)
      assert asked() == [:level]
    end

    test "a rule that needs a fact is tried after those that do not, in whatever order they are written" do
      server = %Caller{internal?: true, answers: %{active?: true}}
      assert [_] = @domain.late(server)
      assert asked() == []
      assert [_] = @domain.late(ann())
      assert asked() == [:active?]
      assert [] = @domain.late(ann(active?: false))
    end

    for {read, fact} <- [parent_fact: :active?, input_fact: :level] do
      test "a rule using #{read} waits for the rules that need no fact" do
        caller = ann(level: 1)
        assert [_] = @domain.unquote(read)(%{caller | internal?: true})
        assert asked() == []
        assert [_] = @domain.unquote(read)(caller)
        assert unquote(fact) in asked()
      end
    end

    test "one call asks once, however often its rules, masks and inner calls read it", c do
      assert {:ok, :ok} = @domain.for_people(ann(), %{})
      assert asked() == [:active?]
      assert [%Note{subject: "a"}] = @domain.notes(ann())
      assert asked() == [:active?]
      assert %Roost.Page{} = @domain.notes(ann(), page: [limit: 1])
      assert asked() == [:active?]
      assert {:ok, %Note{version: 2}} = @domain.touch(ann(), c.id)
      assert asked() == [:active?]
      assert {:ok, %Note{}} = @domain.add(ann(), %{subject: "b"})
      assert asked() == [:active?]
      assert {:ok, true} = @domain.many(ann(), %{id: c.id})
      assert asked() == [:active?]
      assert @domain.can?(ann(), :touch, c.id)
      assert asked() == [:active?]
      assert [_, _] = @repo.all(Roost.query(ann(), Note))
      assert asked() == [:active?]
      assert {:ok, %{allowed?: true}} = Roost.explain(@domain, ann(), :touch, c.id)
      assert asked() == [:active?]
    end

    test "the next call asks again, so an answer never outlives its call", c do
      scope = ann(active?: fn -> Process.get(:active?) end)
      Process.put(:active?, true)
      assert [_] = @domain.notes(scope)
      Process.put(:active?, false)
      assert [] = @domain.notes(scope)
      assert {:error, :not_found} = @domain.touch(scope, c.id)
      assert {:error, :not_allowed} = @domain.for_people(scope, %{})
      refute Caller.active?(scope)
    end

    test "a callback asks about the committed session, even inside a longer call" do
      import Ecto.Query, only: [from: 2]
      alias Roost.Test.Desk.Agent
      active = from(a in Agent, where: a.active?)
      scope = %{ann(active?: fn -> @repo.exists?(active, trusted: true) end) | now: Roost.Test.DeskSeed.now()}

      Roost.Scope.once(fn ->
        assert [_] = @domain.notes(scope)

        assert {:ok, :done} =
                 @domain.transact(fn ->
                   @repo.update_all(active, [set: [active?: false]], trusted: true)
                   Roost.Transaction.after_commit(@repo, fn -> send(self(), {:visible, @domain.notes(scope)}) end)
                   {:ok, :done}
                 end)

        assert_received {:visible, []}
        assert [_] = @domain.notes(scope)
        assert asked() == [:active?, :active?]
      end)

      assert [] = @domain.notes(scope)
    end

    test "once/1 makes several calls one, and leaves nothing behind", c do
      Roost.Scope.once(fn ->
        assert [_] = @domain.notes(ann())
        assert {:ok, _} = @domain.for_people(ann(), %{})
      end)

      # Two scopes, for a call fills in its clock.
      before = Process.get_keys()
      asked()
      catch_throw(Roost.Scope.once(fn -> @domain.touch(ann(), c.id) && throw(:out) end))
      assert Process.get_keys() -- before == []
      asked()
      Caller.active?(ann())
      assert asked() == [:active?]
    end

    test "the answer of one scope is never that of another" do
      Roost.Scope.once(fn ->
        assert Caller.active?(ann())
        refute Caller.active?(ann(active?: false))
        refute Caller.person?(%{ann() | actor: :bob})
        assert Caller.person?(ann())
      end)
    end

    test "a fact that is false, missing or no boolean opens nothing", c do
      for answer <- [false, nil] do
        scope = ann(active?: answer)
        assert [] = @domain.notes(scope)
        assert {:error, :not_allowed} = @domain.add(scope, %{subject: "b"})
        refute @domain.can?(scope, :touch, c.id)
      end

      for answer <- [false, nil], do: assert({:error, :not_allowed} = @domain.by_level(ann(level: answer), %{}))
      assert_raise ArgumentError, fn -> @domain.by_level(ann(level: "yes"), %{}) end
      assert_raise ArgumentError, fn -> @domain.notes(ann(active?: "yes")) end
    end

    test "a fact holds any value a rule can compare" do
      assert [_] = @domain.low(ann(level: 3))
      assert [] = @domain.low(ann(level: 0))
      assert [_] = @domain.regional(ann(region: "north"))
      assert_raise ArgumentError, ~r/region is nil/, fn -> @domain.regional(ann()) end
    end

    test "a fact that raises fails the call, and is asked again", c do
      scope = ann(active?: fn -> raise "no database" end)
      assert_raise RuntimeError, "no database", fn -> @domain.notes(scope) end
      assert_raise RuntimeError, "no database", fn -> @domain.for_people(scope, %{}) end

      Roost.Scope.once(fn ->
        for _ <- 1..2, do: assert_raise(RuntimeError, fn -> Caller.active?(scope) end)
      end)

      assert length(asked()) == 4
      assert [_] = @domain.notes(ann())
      assert {:ok, _} = @domain.touch(ann(), c.id)
    end
  end
end

defmodule Roost.ScopeFactsTest.Declared do
  use ExUnit.Case, async: true
  alias Roost.ScopeFactsTest.Caller

  test "one call keeps one implicit second across scopes, even if a fact is slow" do
    alias Roost.Scope

    first =
      Scope.once(fn ->
        first = Scope.prepare(%Caller{}).now
        # Span a whole UTC second without relying on when this test was scheduled.
        Process.sleep(1_001)
        assert Scope.once(fn -> Scope.prepare(%{}).now end) == first
        assert Scope.now(%{now: ~U[2001-02-03 04:05:06Z]}) == ~U[2001-02-03 04:05:06Z]
        first
      end)

    assert DateTime.after?(Scope.now(%Caller{}), first)
  end

  test "Elixir code calls the function, and cannot take the fact for a field" do
    scope = %Caller{actor: :ann, answers: %{active?: false}}
    refute Caller.active?(scope)
    # scope.active? does not compile without a warning, and raises.
    assert_raise KeyError, fn -> apply(Map, :fetch!, [scope, :active?]) end
  end

  test "a fact that reads itself says so" do
    assert_raise ArgumentError, ~r/circular\? of .*Caller reads itself/, fn -> Caller.circular?(%Caller{actor: 1}) end
  end

  for {what, body, message} <- [
        {"twice", "defstruct [:actor]\nfact a?(s), do: s.actor\nfact a?(s), do: s", "declares the fact a? twice"},
        {"beside a field of its name", "defstruct [:actor, :a?]\nfact a?(s), do: s.actor", "a field a? and a fact a?"},
        {"without a scope", "defstruct [:actor]\nfact a?(), do: true", "takes a name and the scope"},
        {"named actor", "defstruct [:actor]\nfact actor(s), do: s", "takes a name and the scope"}
      ] do
    test "a fact declared #{what} does not compile" do
      source =
        "defmodule Roost.ScopeFactsTest.Bad#{System.unique_integer([:positive])} do\nuse Roost.Scope\n#{unquote(body)}\nend"

      error = assert_raise ArgumentError, fn -> Code.compile_string(source) end
      assert error.message =~ unquote(message)
    end
  end
end
