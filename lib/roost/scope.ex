defmodule Roost.Scope do
  @moduledoc """
  A scope is the value an application already passes around, first in every context function.
  Roost needs to know which part is the actor and which is the tenant.

  A plain map with `:actor`, `:tenant` and `:now` works. A struct can declare where those live
  and which facts are required:

      defmodule Helpdesk.Scope do
        use Roost.Scope, actor: :user, tenant: :org_id, required: [:tenant, actor: [:id, :role]]
        defstruct [:user, :org_id, :now]
      end

  The scope is trusted input. A rule that reads a fact the scope does not have raises, and so
  does a rule that reads a required fact that is `nil`. `now()` in an expression is the scope's
  `:now`. If you use `now()` or `ago/2`, include `:now` in your scope's `defstruct`. Roost fills
  a nil clock once per call with the current UTC second. A plain map may omit the key. Supply
  a UTC `DateTime` to choose the instant. A column count in `ago/2` requires a whole-second clock.

  `required:` takes `:actor`, `:tenant` and the struct's own keys. A required fact inside another
  (`actor: [:id, :role]`) requires the outer one too.

  ## Facts asked for when they are needed

  A scope is built before anybody knows which rules will run. A fact that costs a query, such as whether a session
  is still active, is declared with `fact` in the scope's module, and found out when a rule or a gate
  first reads it:

      defmodule MyApp.Caller do
        use Roost.Scope
        defstruct [:actor, :tenant, :now]

        fact active?(scope), do: MyApp.Sessions.active?(scope.actor)
        fact person?(scope), do: is_struct(scope.actor, MyApp.Person) and active?(scope)
      end

  A rule reads `scope.person?`, as it reads a field. An operation with `allow: true`, whose rules do not read it either,
  never asks. In Elixir it is the function `MyApp.Caller.person?(scope)`. `scope.person?` there raises, since the struct has no
  such field, and a pattern on it does not match.

  Within one call of a domain a fact is asked for once, also by the operations its body calls with the same scope. The
  next call asks again, so a page that stays open does not go on with an old answer. `once/1` makes several calls one.
  Event handlers and callbacks after commit start fresh. A commit can change the answer.
  """

  defmacro __using__(opts) do
    opts = Keyword.validate!(opts, actor: :actor, tenant: :tenant, required: [])
    {actor, tenant} = {opts[:actor], opts[:tenant]}

    # `:actor` and `:tenant` name those facts whatever the struct calls them; its own keys work too.
    required =
      for [key | rest] <- required_paths(opts[:required]),
          do: [Map.get(%{actor: actor, tenant: tenant}, key, key) | rest]

    quote do
      import Roost.Scope, only: [fact: 2]
      Module.register_attribute(__MODULE__, :roost_facts, accumulate: true)
      @before_compile Roost.Scope
      @after_compile Roost.Scope

      @doc false
      def __roost_scope__(:actor), do: unquote(actor)
      def __roost_scope__(:tenant), do: unquote(tenant)
      def __roost_scope__(:required), do: unquote(Macro.escape(required))
    end
  end

  @doc "Declares a fact that is asked for when it is first read. The body is a function of the scope."
  defmacro fact(head, do: body) do
    {name, arg} =
      case head do
        {name, _, [arg]} when is_atom(name) and name not in [:when, :actor, :tenant, :now] ->
          {name, arg}

        _ ->
          raise ArgumentError,
                "fact takes a name and the scope, as in fact active?(scope), do: ..., got: #{Macro.to_string(head)}"
      end

    quote do
      @roost_facts unquote(name)
      @doc "The fact `#{unquote(name)}` of a scope, asked for once in a call (`Roost.Scope`)."
      def unquote(name)(%__MODULE__{} = scope),
        do: Roost.Scope.ask(scope, unquote(name), fn unquote(arg) -> unquote(body) end)
    end
  end

  defmacro __before_compile__(env) do
    facts = Module.get_attribute(env.module, :roost_facts)

    for name <- facts -- Enum.uniq(facts),
        do: raise(ArgumentError, "#{inspect(env.module)} declares the fact #{name} twice")

    quote do
      def __roost_scope__(:facts), do: unquote(facts)
    end
  end

  @doc false
  # A field would hide the fact from Elixir code, and the fact the field from a rule.
  def __after_compile__(%{module: module}, _bytecode) do
    for name <- module.__roost_scope__(:facts), function_exported?(module, :__struct__, 0) do
      if is_map_key(module.__struct__(), name),
        do: raise(ArgumentError, "#{inspect(module)} has a field #{name} and a fact #{name}; keep one of them")
    end
  end

  # The answers of the call that is running, or nil outside one.
  @answers {__MODULE__, :answers}

  @doc """
  Runs `fun` as one call. It shares one default clock and asks once for each fact of a scope. Every operation, read and check
  does this for itself. A surface does it for a request, which may ask the gates of many operations.
  """
  def once(fun), do: if(Process.get(@answers), do: fun.(), else: with_answers(%{}, fun))

  @doc "Runs one call with the clock set on the scope passed to `fun`."
  def once(scope, fun), do: once(fn -> fun.(prepare(scope)) end)

  @doc false
  # Work after a commit belongs to a new call even when it runs in this process.
  def outside(fun), do: with_answers(nil, fun)

  defp with_answers(answers, fun) do
    previous = Process.put(@answers, answers)

    try do
      fun.()
    after
      if previous, do: Process.put(@answers, previous), else: Process.delete(@answers)
    end
  end

  @doc false
  # Kept for this very scope: another one, though of the same actor, asks for itself.
  def ask(scope, name, fun) do
    once(fn ->
      key = {scope, name}

      case Process.get(@answers) do
        %{^key => {:ok, answer}} ->
          answer

        %{^key => :asking} ->
          raise ArgumentError, "the fact #{name} of #{inspect(scope.__struct__)} reads itself"

        _ ->
          remember(key, :asking)

          try do
            answer = fun.(scope)
            remember(key, {:ok, answer})
            answer
          after
            # A fact that raised was not answered.
            if Process.get(@answers)[key] == :asking, do: Process.put(@answers, Map.delete(Process.get(@answers), key))
          end
      end
    end)
  end

  defp remember(key, answer), do: Process.put(@answers, Map.put(Process.get(@answers), key, answer))

  @doc false
  def required_paths(spec) do
    Enum.flat_map(List.wrap(spec), fn
      {key, nested} -> Enum.map(required_paths(nested), &[key | &1])
      key when is_atom(key) -> [[key]]
    end)
  end

  defp declared?(%mod{}), do: Code.ensure_loaded?(mod) and function_exported?(mod, :__roost_scope__, 1)

  @doc "The actor of a scope."
  def actor(scope), do: fetch!(scope, [:actor])

  @doc "The tenant of a scope."
  def tenant(scope), do: fetch!(scope, [:tenant])

  @doc false
  # The actor or the tenant, or nil when the scope has none: what an event reports.
  def peek(scope, name) when name in [:actor, :tenant], do: Map.get(scope, key(scope, name))

  @doc "The time `now()` stands for."
  def now(%mod{} = scope) when not is_map_key(scope, :now),
    do: raise(ArgumentError, "#{inspect(mod)} needs a clock for now() or ago(). Add :now to its defstruct")

  def now(%{now: now}) when not is_nil(now), do: now

  # A gate and the query that follows can each prepare the original scope.
  # Give both the same instant, also keeping their fact keys identical.
  def now(scope) when is_map(scope) do
    case Process.get(@answers) do
      %{clock: now} ->
        now

      answers ->
        now = DateTime.truncate(DateTime.utc_now(), :second)
        if answers, do: remember(:clock, now)
        now
    end
  end

  @doc "Fills in `:now`, so that every part of one call sees the same instant."
  def prepare(%_{} = scope) when not is_map_key(scope, :now), do: scope
  def prepare(%{now: now} = scope) when not is_nil(now), do: scope
  def prepare(scope) when is_map(scope), do: Map.put(scope, :now, now(scope))
  def prepare(_), do: raise(ArgumentError, "a scope must be a map or a struct")

  @doc """
  Reads a fact. Paths start with `:actor`, `:tenant`, or any other key of the scope.
  A missing key raises; a required fact that is `nil` raises. A `fact` of the scope is asked for.
  """
  def fetch!(scope, [name | path]) when name in [:actor, :tenant],
    do: dig(scope, [key(scope, name) | path], [], required(scope))

  def fetch!(%mod{} = scope, [name | path]) do
    if declared?(scope) and name in mod.__roost_scope__(:facts),
      do: dig(apply(mod, name, [scope]), path, [name], required(scope)),
      else: dig(scope, [name | path], [], required(scope))
  end

  def fetch!(scope, path), do: dig(scope, path, [], required(scope))

  @doc false
  # Whether `e`, over a row of `schema`, reads a `fact`, itself or through a derived field. Not whether it will be asked.
  def asks?(scope, schema, e) do
    case scope do
      %mod{} ->
        declared?(scope) and mod.__roost_scope__(:facts) != [] and asks(mod.__roost_scope__(:facts), schema, e, [])

      _ ->
        false
    end
  end

  defp asks(facts, schema, e, seen) do
    Enum.any?(Roost.Expr.references(e), fn
      {:scope, [name | _]} -> name in facts
      {:ref, path, name} -> derived(facts, Enum.reduce(path, schema, &related(&2, &1)), name, seen)
      _ -> false
    end)
  end

  defp derived(_facts, nil, _name, _seen), do: false

  defp derived(facts, schema, name, seen) do
    d = Roost.Schema.derived(schema, name)
    key = {schema, name}
    d != nil and d.expr != nil and key not in seen and asks(facts, schema, d.expr, [key | seen])
  end

  # A mistaken name is reported where the rule is checked.
  defp related(nil, _rel), do: nil

  defp related(schema, rel) do
    case Roost.Schema.relationship(schema, rel) do
      {:ok, assoc} -> if Roost.Schema.schema?(assoc.related), do: assoc.related
      _ -> nil
    end
  end

  # Required facts are kept under the struct's own key names.
  defp key(%mod{} = scope, name), do: if(declared?(scope), do: mod.__roost_scope__(name), else: name)
  defp key(_scope, name), do: name

  defp required(%mod{} = scope), do: if(declared?(scope), do: mod.__roost_scope__(:required), else: [])
  defp required(_), do: []

  defp dig(value, path, prefix, required) do
    check_required!(value, prefix, required)

    case path do
      [] ->
        value

      [key | rest] ->
        next =
          case value do
            nil ->
              nil

            %{} = map when is_map_key(map, key) ->
              Map.fetch!(map, key)

            _ ->
              parent = if prefix == [], do: "the scope", else: Enum.join(prefix, ".")
              raise ArgumentError, "a rule reads #{inspect(key)}, which is missing from #{parent}"
          end

        dig(next, rest, prefix ++ [key], required)
    end
  end

  defp check_required!(nil, prefix, required) when prefix != [] do
    if Enum.any?(required, &List.starts_with?(&1, prefix)),
      do: raise(ArgumentError, "the scope's required fact #{Enum.join(prefix, ".")} is nil")
  end

  defp check_required!(_, _, _), do: :ok
end
