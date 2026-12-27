defmodule Roost.Mcp do
  @moduledoc """
  A domain's operations as tools for agents, over the Model Context Protocol. It lives outside the domain
  and reads entries of `Roost.Manifest`. The name, the description, the input and output schemas and the hints of a
  tool all come from the operation, and a call runs it with the caller's own scope.

  For a local agent, give the tools the scope of the person it works for:

      defmodule Helpdesk.Finder do
        use Roost.Mcp, domain: Helpdesk.Support
        tool :search_tickets, fields: [:id, :subject, :status], max_page_size: 5
      end

      Helpdesk.Finder.tools(scope)
      Helpdesk.Finder.call_tool("search_tickets", %{"text" => "printer"}, scope)

  To offer an HTTP endpoint too, add Plug to the application and supply `scope:`:

      defmodule HelpdeskWeb.Tools do
        use Roost.Mcp, domain: Helpdesk.Support, scope: fn conn -> conn.assigns.current_scope end, name: "Helpdesk"

        tool :list_tickets, fields: [:id, :subject, :status, :overdue?], filter: [:status], sort: [:subject]
        tool :close_ticket, fields: [:id, :status, :closed_at], idempotent: true
        tool :team_report, read_only: true, open_world: false
      end

      # In a Phoenix router, behind whatever authenticates the caller
      forward "/mcp", HelpdeskWeb.Tools

  Nothing is a tool until it is listed. Choose row fields with `fields:`.
  A read fetches these fields. A write must include any derived fields in its
  `load:`, including on a `defoperation`. The tool does no follow-up read.
  An acknowledgement can also name the written row by id. A
  description written on the operation, on an argument or on a field (`description:`) is what the agent
  reads.

  ## What a tool takes and answers

    * each read takes its declared `args:` at the top level, with the same constraints as its form
    * a list read also takes each `filter:` field, `sort`, `limit` and `cursor`, and answers
      `{"results": [...], "next_cursor": ...}`
    * a read with `by:` takes that field; a write on a row takes `id`; both answer the row's `fields:`
    * a create, a write and a custom operation take what the operation accepts, at the top level
    * a create with `returns: :outcome` answers `{"outcome": "written" | "kept", "result": ...}`
    * a custom operation answers its `returns:`. Choose `fields:` for one row or a flat list of rows.
      Any answer other than an object is put under `"result"`
    * a write whose row the caller can no longer read answers `{"id": ..., "visible": false}`, and a hard
      delete `{"id": ..., "deleted": true}`. A declared hard delete takes no `fields:`.
      Choose fields that distinguish a returned row from either acknowledgement the tool can give.

  A list tool must include the primary key, every `sort:` field and the read's default
  sort fields in `fields:`. The cursor contains their values.

  An argument no tool takes is refused by name, so that a misspelled one is not silently ignored.

  A failure is a result with `isError` and `{"error": code}`: `invalid`, with `fields`, for input that does
  not validate, or the operation's own `not_found`, `not_allowed` or other atom. `errors:` replaces that:
  a function that is given the reason, or an exception the operation raised, and the scope, and returns a map,
  or nil to leave it as it is. An exception it does not answer is raised again.

  A caller whose scope an operation's `allow:` refuses does not see that tool in the list.

  ## Options of `use Roost.Mcp`

  `domain:`, `scope:` (a function of the conn, only for HTTP), `name:`, `version:` ("1"), `instructions:` (a string, or a
  function of no arguments), `errors:` and `origins:`, the browser origins to accept besides this machine's
  own, or `:any` where no request is trusted for where it comes from, as when each needs a token.

  ## Options of `tool`

  `fields:`, `filter:`, `sort:` and `max_page_size:` as in the JSON:API package; `title:`; `domain:`, for an
  operation of another domain; and the hints, where the derived ones are wrong: `read_only:`,
  `destructive:`, `idempotent:` and `open_world:`. A read is read-only. A create only adds unless
  it has `replace:`. An update, delete or transition can change existing data. Mark a write
  `idempotent: true` only when repeating it with the same arguments has no additional effect.
  A conflict key can be nullable, an upsert can add to a counter, and a transition can loop.
  A custom operation could do anything, and its hints say so until told otherwise.

  ## Protocol

  `Roost.Mcp.Protocol` answers revisions 2025-03-26 to 2025-11-25, which open with `initialize`, and
  2026-07-28, which declares itself in every request. The server keeps no session, streams nothing and
  offers tools only. `handle/3` answers one message without HTTP, for tests or a server of your own.
  """

  @hints [:read_only, :destructive, :idempotent, :open_world]
  @list_options [:filter, :sort, :max_page_size]

  defmacro __using__(opts) do
    opts = Keyword.validate!(opts, [:domain, :scope, :name, :instructions, :errors, version: "1", origins: []])

    quote do
      import Roost.Mcp, only: [tool: 1, tool: 2]
      Module.register_attribute(__MODULE__, :roost_tools, accumulate: true)
      @before_compile Roost.Mcp
      @after_verify Roost.Mcp

      @doc false
      def __roost_mcp__(:domain), do: unquote(opts[:domain])
      def __roost_mcp__(:name), do: unquote(opts[:name] || inspect(__CALLER__.module))
      def __roost_mcp__(:version), do: unquote(opts[:version])
      def __roost_mcp__(:instructions), do: unquote(opts[:instructions])
      def __roost_mcp__(:errors), do: unquote(opts[:errors])
      unquote(plug(opts))
    end
  end

  defp plug(opts) do
    cond do
      not Keyword.has_key?(opts, :scope) ->
        if opts[:origins] != [], do: raise(ArgumentError, "origins: needs scope: to serve tools over HTTP")

      not Code.ensure_loaded?(Plug.Conn) ->
        raise ArgumentError, "scope: needs Plug for HTTP. Add :plug to your dependencies"

      true ->
        quote do
          def __roost_mcp__(:origins), do: unquote(opts[:origins])
          @doc false
          def __roost_mcp__(:scope, conn), do: unquote(opts[:scope]).(conn)

          @behaviour Plug
          @impl Plug
          def init(opts), do: opts
          @impl Plug
          def call(conn, _opts), do: Roost.Mcp.Plug.call(__MODULE__, conn)
        end
    end
  end

  @doc "Offers one operation as a tool."
  defmacro tool(operation, opts \\ []) do
    quote do
      @roost_tools {unquote(operation), unquote(opts)}
    end
  end

  defmacro __before_compile__(env) do
    tools = env.module |> Module.get_attribute(:roost_tools) |> Enum.reverse()
    index = Map.new(tools, fn {name, _} = tool -> {Atom.to_string(name), tool} end)

    quote do
      @doc false
      def __roost_mcp__(:tools), do: unquote(Macro.escape(tools))
      def __roost_mcp__(:tool_index), do: unquote(Macro.escape(index))

      @doc "The tools as `tools/list` describes them; with a scope, those its caller may call."
      def tools, do: Roost.Mcp.tools(__MODULE__)
      def tools(scope), do: Roost.Mcp.list(__MODULE__, scope)

      @doc "Calls one tool with a string-keyed map. Answers `{:ok, map}`, `{:error, map}` or `:unknown`."
      def call_tool(name, arguments, scope), do: Roost.Mcp.call(__MODULE__, name, arguments, scope)

      @doc "Answers one JSON-RPC message, given as a map: `{status, map}`, or `{202, nil}` for a notification."
      def handle(message, scope, headers \\ %{}),
        do: Roost.Mcp.Protocol.handle(__MODULE__, message, scope, headers)
    end
  end

  @doc false
  def __after_verify__(server) do
    names = Enum.map(tools(server), & &1["name"])
    twice = Enum.uniq(names -- Enum.uniq(names))
    if twice != [], do: raise(ArgumentError, "#{inspect(server)} offers #{Enum.join(twice, " and ")} twice")
    :ok
  end

  # ------------------------------------------------------------ what a tool is

  @doc false
  def tools(server), do: Enum.map(declared(server), & &1.definition)

  defp declared(server), do: Enum.map(server.__roost_mcp__(:tools), &build(server, &1))

  defp build(server, {name, opts}) do
    domain = opts[:domain] || server.__roost_mcp__(:domain)

    if domain == nil or not Roost.Domain.domain?(domain),
      do: raise(ArgumentError, "#{inspect(server)}: tool #{name}: domain: #{inspect(domain)} is not a Roost domain")

    op = Roost.Manifest.operation!(domain, name)
    form = form(op)
    row = if form in [:action, :custom_write], do: Roost.Operation.row_type(op.returns), else: op.schema
    many? = form == :list or match?({:array, _}, op.returns)

    tool = %{
      domain: domain,
      op: op,
      form: form,
      row: row,
      many?: many?,
      opts: Keyword.delete(opts, :domain),
      key: Roost.Surface.key(op)
    }

    # A domain can change without recompiling the module that lists the tools.
    # Check the selected signature, including its result shape, before the call.
    check!(tool)
    Map.put(tool, :definition, definition(tool))
  end

  defp definition(%{op: op, opts: opts, form: form} = tool) do
    title = title(op, opts)

    %{
      "name" => Atom.to_string(op.name),
      "title" => title,
      "inputSchema" => Map.put(input(tool), "additionalProperties", false),
      "outputSchema" => output(tool),
      "annotations" => Map.put(hints(op, form, opts), "title", title)
    }
    |> Roost.Json.described(op.description)
  end

  defp form(%{kind: :read, by: nil}), do: :list
  defp form(%{kind: :read}), do: :get
  defp form(%{kind: :create}), do: :create
  defp form(%{kind: :action}), do: :action
  defp form(%{custom: %{run: true}}), do: :custom_write
  defp form(%{kind: :delete, set: []}), do: :hard_delete
  defp form(_), do: :write

  defp check!(%{op: op, form: form, opts: opts} = tool) do
    label = "tool #{op.name}"
    refuse = fn why -> raise ArgumentError, "#{label}: #{why}" end
    row? = tool.row != nil and form != :hard_delete
    known = [:title | @hints] ++ if(row?, do: [:fields], else: []) ++ if(form == :list, do: @list_options, else: [])
    unknown = Keyword.keys(opts) -- known
    if unknown != [], do: refuse.("#{inspect(unknown)} are not options of this kind of operation")

    if op.target == :many, do: refuse.("a tool names one row, and target: :many takes a list or a filter")
    if tool.row == nil and op.returns == :any and form in [:action, :custom_write], do: refuse.("needs returns:")
    if row? and opts[:fields] in [nil, []], do: refuse.("needs fields:, the fields of the row to show")

    for hint <- @hints, Keyword.has_key?(opts, hint), not is_boolean(opts[hint]), do: refuse.("#{hint}: is a boolean")

    inputs = Enum.map(op.accept ++ op.args, & &1.name)
    if tool.key in inputs, do: refuse.("#{tool.key} names the row, and the operation takes an input of that name")
    taken = [:sort, :limit, :cursor]

    for name <- inputs,
        form == :list,
        name in taken,
        do: refuse.("an argument cannot be named #{name}, which a list tool takes itself")

    for f <- opts[:filter] || [],
        f in taken,
        do: refuse.("a filter cannot be named #{f}, which a list tool takes itself")

    if tool.row && tool.form not in [:list, :get] && not match?([_], tool.row.__schema__(:primary_key)),
      do: refuse.("a tool that writes a row needs one primary key")

    if tool.row, do: Roost.Surface.check!(%{op | schema: tool.row}, opts, label)
  end

  defp title(op, opts),
    do: opts[:title] || op.name |> Atom.to_string() |> String.split("_") |> Enum.map_join(" ", &cap/1)

  defp cap(word), do: String.capitalize(word)

  defp hints(op, form, opts) do
    {read_only, destructive, open} =
      case form do
        f when f in [:list, :get] -> {true, false, false}
        :create -> {false, op.replace != [], false}
        f when f in [:write, :hard_delete] -> {false, true, false}
        _ -> {false, true, true}
      end

    # A tool said to only read has nothing to destroy.
    read_only = Keyword.get(opts, :read_only, read_only)

    %{
      "readOnlyHint" => read_only,
      "destructiveHint" => Keyword.get(opts, :destructive, destructive and not read_only),
      "idempotentHint" => Keyword.get(opts, :idempotent, read_only),
      "openWorldHint" => Keyword.get(opts, :open_world, open)
    }
  end

  # ------------------------------------------------------------------- schemas

  defp input(%{form: :list} = tool) do
    sorts = for f <- tool.opts[:sort] || [], s <- ["#{f}", "-#{f}"], do: s

    props =
      Map.new(tool.opts[:filter] || [], &{Atom.to_string(&1), type(tool.op.schema, &1)})
      |> Map.merge(%{
        "limit" => %{"type" => "integer", "minimum" => 1, "maximum" => max(tool)},
        "cursor" => %{
          "type" => "string",
          "description" => "next_cursor from the previous page; omit it for the first page."
        }
      })

    sort = %{"type" => "string", "enum" => sorts, "description" => "A field to sort by; - puts the largest first."}
    props = if sorts == [], do: props, else: Map.put(props, "sort", sort)
    update_in(Roost.Json.input(tool.op), ["properties"], &Map.merge(&1, props))
  end

  defp input(tool) do
    base = Roost.Json.input(tool.op)

    if tool.key do
      schema = tool.op.schema
      field = if tool.form == :get, do: tool.key, else: hd(schema.__schema__(:primary_key))
      key = Atom.to_string(tool.key)
      base |> put_in(["properties", key], type(schema, field)) |> Map.update!("required", &[key | &1])
    else
      base
    end
  end

  # A field, with what its schema says of it.
  defp type(schema, field) do
    schema
    |> Roost.Manifest.type(field)
    |> Roost.Json.type()
    |> Roost.Json.described(schema.__roost__(:descriptions)[field])
  end

  defp output(%{form: :list} = tool) do
    object(%{
      "results" => %{"type" => "array", "items" => row_schema(tool)},
      "next_cursor" => %{"type" => ["string", "null"], "description" => "Pass it as cursor for the next page."}
    })
  end

  defp output(%{op: %{returns: :outcome}} = tool),
    do: object(%{"outcome" => Roost.Json.type({:enum, Roost.Manifest.outcomes()}), "result" => row_schema(tool)})

  defp output(%{row: nil} = tool) do
    schema = Roost.Json.result(tool.op.returns)
    if object_result?(tool), do: schema, else: under_result(schema)
  end

  defp output(%{form: :hard_delete} = tool), do: acknowledgement(tool, "deleted")
  defp output(%{many?: true} = tool), do: under_result(%{"type" => "array", "items" => row_schema(tool)})
  defp output(tool), do: row_schema(tool)

  defp under_result(schema), do: object(%{"result" => schema})

  # A row can have its own visible or deleted field. Acknowledgements
  # are alternative answers and cannot change those fields' types.
  defp row_schema(tool) do
    fields = Map.new(tool.opts[:fields], &{Atom.to_string(&1), Roost.Json.nullable(type(tool.row, &1))})

    if tool.form in [:list, :get] do
      object(fields)
    else
      deletes? = tool.form == :custom_write and tool.op.kind == :delete and tool.row == tool.op.schema
      flags = if deletes?, do: ["visible", "deleted"], else: ["visible"]

      for flag <- flags,
          map_size(fields) == 2,
          is_map_key(fields, "id"),
          "boolean" in List.wrap(fields[flag]["type"]) do
        raise ArgumentError,
              "tool #{tool.op.name}: fields: [:id, :#{flag}] is indistinguishable from an acknowledgement. Choose another field"
      end

      %{"type" => "object", "anyOf" => [object(fields) | Enum.map(flags, &acknowledgement(tool, &1))]}
    end
  end

  defp acknowledgement(tool, kind) do
    [key] = tool.row.__schema__(:primary_key)
    id = type(tool.row, key)

    case kind do
      "deleted" ->
        object(%{"id" => id, "deleted" => %{"const" => true}})

      "visible" ->
        mark = %{"const" => false, "description" => "The operation succeeded. You cannot read this row."}
        object(%{"id" => Roost.Json.nullable(id), "visible" => mark})
    end
  end

  defp object(props),
    do: %{
      "type" => "object",
      "properties" => props,
      "required" => Enum.sort(Map.keys(props)),
      "additionalProperties" => false
    }

  defp max(tool), do: tool.opts[:max_page_size] || 100

  # --------------------------------------------------------------------- calls

  @doc false
  def list(server, scope) do
    Roost.Scope.once(scope, fn scope ->
      for tool <- declared(server), Roost.Operation.allowed?(tool.op, scope), do: tool.definition
    end)
  end

  @doc false
  def call(server, name, arguments, scope),
    do: Roost.Scope.once(fn -> call_once(server, name, arguments, scope) end)

  defp call_once(server, name, arguments, scope) do
    case Map.get(server.__roost_mcp__(:tool_index), name) do
      nil ->
        :unknown

      declaration ->
        tool = build(server, declaration)
        tool |> run(arguments, scope) |> answer(tool, scope, server)
    end
  rescue
    e ->
      case server.__roost_mcp__(:errors) && server.__roost_mcp__(:errors).(e, scope) do
        %{} = error -> {:error, Roost.Json.encode(error)}
        _ -> reraise e, __STACKTRACE__
      end
  end

  defp run(tool, nil, scope), do: run(tool, %{}, scope)

  defp run(tool, arguments, scope) when is_map(arguments) and not is_struct(arguments) do
    unknown = Map.keys(arguments) -- Map.keys(tool.definition["inputSchema"]["properties"])

    cond do
      unknown == [] ->
        perform(tool, arguments, scope)

      Enum.all?(unknown, &is_binary/1) ->
        {:invalid, for(name <- Enum.sort(unknown), do: {name, "is not an argument of this tool"})}

      true ->
        {:invalid, [{"arguments", "keys must be strings"}]}
    end
  end

  defp run(_, _, _), do: {:invalid, [{"arguments", "must be an object"}]}

  defp perform(%{form: :list} = tool, arguments, scope) do
    with {:ok, wheres} <- filters(tool, arguments),
         {:ok, order} <- order(tool, arguments["sort"]),
         {:ok, limit} <- limit(tool, arguments["limit"]) do
      loads = Roost.Surface.loads(tool, tool.opts[:fields])
      page = [limit: limit, after: arguments["cursor"]]
      Roost.Surface.read(tool, scope, nil, arguments, where: wheres, order_by: order, load: loads, page: page)
    end
  rescue
    e in ArgumentError ->
      if e.message == "invalid page cursor",
        do: {:invalid, [{"cursor", "is invalid"}]},
        else: reraise(e, __STACKTRACE__)
  end

  defp perform(%{key: nil} = tool, arguments, scope), do: apply(tool.domain, tool.op.name, [scope, arguments])

  defp perform(tool, arguments, scope) do
    case Map.pop(arguments, Atom.to_string(tool.key)) do
      {nil, _} ->
        {:invalid, [{Atom.to_string(tool.key), "can't be blank"}]}

      {value, _} when is_list(value) or is_map(value) ->
        {:invalid, [{Atom.to_string(tool.key), "is invalid"}]}

      {value, arguments} when tool.form == :get ->
        loads = Roost.Surface.loads(tool, tool.opts[:fields])
        Roost.Surface.read(tool, scope, value, arguments, load: loads)

      {value, arguments} ->
        apply(tool.domain, tool.op.name, [scope, value, arguments])
    end
  end

  # An argument that is null is one that was not given.
  defp filters(tool, arguments) do
    given = for f <- tool.opts[:filter] || [], v <- [arguments[Atom.to_string(f)]], v != nil, do: {f, v}

    Enum.reduce_while(given, {:ok, []}, fn {f, v}, {:ok, wheres} ->
      case Roost.Manifest.cast_filter(tool.op.schema, f, v) do
        {:ok, v} -> {:cont, {:ok, [{:op, :==, [{:ref, [], f}, {:lit, v}]} | wheres]}}
        _ -> {:halt, {:invalid, [{Atom.to_string(f), "is invalid"}]}}
      end
    end)
  end

  defp order(_tool, nil), do: {:ok, []}

  defp order(tool, sort) do
    case Roost.Surface.sort(tool.opts[:sort] || [], sort) do
      nil -> {:invalid, [{"sort", "is invalid"}]}
      pair -> {:ok, [pair]}
    end
  end

  defp limit(tool, nil), do: {:ok, max(tool)}

  defp limit(tool, n) do
    if is_integer(n) and n in 1..max(tool)//1,
      do: {:ok, n},
      else: {:invalid, [{"limit", "must be between 1 and #{max(tool)}"}]}
  end

  defp answer({:ok, page}, %{form: :list} = tool, _scope, _server),
    do: {:ok, %{"results" => Enum.map(page.entries, &row(tool, &1)), "next_cursor" => page.after}}

  defp answer({:ok, value}, tool, _scope, _server), do: {:ok, result(tool, value)}

  defp answer({:invalid, fields}, _tool, scope, server),
    do: failure(server, scope, {:invalid, fields}, invalid(fields))

  defp answer({:error, %Ecto.Changeset{} = cs}, _tool, scope, server),
    do: failure(server, scope, cs, invalid(for {f, text} <- Roost.Json.errors(cs), do: {Atom.to_string(f), text}))

  defp answer({:error, reason}, _tool, scope, server) do
    # Any other term is internal to the application, so it is not shown.
    code = if (is_atom(reason) and reason != nil) or is_binary(reason), do: to_string(reason), else: "failed"
    failure(server, scope, reason, %{"error" => code})
  end

  defp failure(server, scope, reason, usual) do
    fun = server.__roost_mcp__(:errors)

    case fun && fun.(reason, scope) do
      %{} = error -> {:error, Roost.Json.encode(error)}
      _ -> {:error, usual}
    end
  end

  defp invalid(fields),
    do: %{"error" => "invalid", "fields" => Enum.group_by(fields, &elem(&1, 0), &elem(&1, 1))}

  defp result(%{op: %{returns: :outcome}} = tool, {tag, value}),
    do: %{"outcome" => Atom.to_string(tag), "result" => row(tool, value)}

  defp result(%{row: nil} = tool, value) do
    encoded = Roost.Json.encode(value)

    if object_result?(tool), do: encoded, else: %{"result" => encoded}
  end

  defp result(%{many?: true} = tool, rows), do: %{"result" => Enum.map(rows, &row(tool, &1))}
  defp result(tool, value), do: row(tool, value)

  defp object_result?(tool), do: match?({:map, _}, tool.op.returns)

  defp row(_tool, %Roost.NotVisible{} = marker), do: Roost.Json.encode(marker)
  defp row(_tool, {:deleted, _} = gone), do: Roost.Json.encode(gone)
  defp row(tool, row), do: row |> Map.take(tool.opts[:fields]) |> Roost.Json.encode()
end
