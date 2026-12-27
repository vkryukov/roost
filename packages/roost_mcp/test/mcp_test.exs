# A domain's operations as MCP tools: what is derived, what a call does, and both protocol generations.
defmodule Roost.McpTest.Label do
  use Roost.Schema

  schema "labels" do
    field(:visible, :string)
  end
end

defmodule Roost.McpTest.Flag do
  use Roost.Schema

  schema "flags" do
    field(:visible, :boolean)
    field(:deleted, :boolean)
  end

  permit :remove_flag, true
end

defmodule Roost.McpTest.Domain do
  use Roost.Domain, repo: Roost.Test.SqliteRepo
  alias Roost.McpTest.Flag
  alias Roost.Test.Desk.{Agent, Case}

  read :limited, Case, args: [limit: :integer], where: sla_hours <= arg.limit
  read :ranked, Case, order_by: [desc: :notes]
  read :by_id, Case, by: :id, args: [id: :integer], where: agent_id == arg.id
  create :open_case, Case, accept: [:subject, :priority, :code, :sla_hours], load: [:label]
  transition :close_case, Case, :status, from: :open, to: :closed, load: [:label], description: "Closes a case."
  update :retitle_case, Case, accept: [:subject]
  delete :purge_case, Case

  defoperation count_days(_scope, args),
    allow: actor.role == :admin,
    description: "Counts days.",
    args: [days: [type: :integer, required: true, max: 9, description: "How many."]],
    returns: :integer do
    if args.days == 9, do: raise("nine"), else: {:ok, args.days}
  end

  defoperation busiest(scope, _args), allow: true, returns: {:array, Agent}, load: [:open_cases] do
    {:ok, Roost.all(repo(), scope, Agent, order_by: [:name])}
  end

  defoperation grouped(_scope, _args), allow: true, returns: {:array, {:array, Agent}}, do: {:ok, [[]]}

  defoperation remove_flag(_scope, _target, _args), on: Flag, kind: :delete, allow: true, returns: Flag do
    {:ok, %Flag{id: 4, visible: false, deleted: true}}
  end

  defoperation audit(_scope, _target, _args),
    on: Case,
    kind: :delete,
    ability: :purge_case,
    allow: true,
    returns: {:array, Flag} do
    {:ok, [%Flag{id: 4, visible: false, deleted: true}]}
  end

  defoperation discard(_scope, target, _args),
    on: Case,
    kind: :delete,
    ability: :purge_case,
    allow: true,
    returns: {:array, Case},
    load: [:label] do
    with {:ok, gone} <- Roost.delete(target), do: {:ok, [gone]}
  end

  defoperation label(scope, _args), allow: true, returns: Roost.McpTest.Label do
    if scope.user.role == :admin,
      do: {:ok, %Roost.McpTest.Label{id: 4, visible: "public"}},
      else: {:ok, %Roost.NotVisible{id: 4}}
  end

  defoperation refuse(_scope, _args), allow: true, returns: {:map, [a: :integer]} do
    {:error, {:secret, 1}}
  end
end

defmodule Roost.McpTest.Anywhere do
  use Roost.Mcp, domain: Roost.McpTest.Domain, scope: &Roost.McpTest.Tools.scope/1, origins: :any
end

defmodule Roost.McpTest.Tools do
  use Roost.Mcp,
    domain: Roost.McpTest.Domain,
    scope: &Roost.McpTest.Tools.scope/1,
    name: "Desk",
    instructions: "Be kind.",
    errors: &Roost.McpTest.Tools.error/2,
    origins: ["https://desk.test"]

  tool :list_cases,
    domain: Roost.Test.Desk.Sqlite,
    fields: [:id, :subject, :status, :notes, :label],
    filter: [:status, :priority],
    sort: [:subject],
    max_page_size: 2

  tool :search, domain: Roost.Test.Search.Sqlite, fields: [:id, :subject], filter: [:priority]
  tool :lookup, domain: Roost.Test.Search.Sqlite, fields: [:id, :subject]
  tool :open_case, fields: [:id, :subject, :label]
  tool :find_agent, domain: Roost.Test.Search.Sqlite, fields: [:id, :name, :open_cases, :overloaded?, :badge]
  tool :close_case, fields: [:id, :status, :label], title: "Close a case", idempotent: true
  tool :retitle_case, fields: [:id, :subject]
  tool :purge_case
  tool :discard, fields: [:id, :label]
  tool :count_days, read_only: true, open_world: false
  tool :busiest, fields: [:name, :open_cases], read_only: true
  tool :label, fields: [:id, :visible]
  tool :refuse
  tool :put_less, domain: Roost.Test.Model.Ops.Sqlite, fields: [:id, :n]
  tool :keep_args, domain: Roost.Test.Model.Ops.Sqlite, fields: [:id, :n]
  tool :keep, domain: Roost.Test.Model.Ops.Sqlite, fields: [:id]
  tool :put_in, domain: Roost.Test.Model.Ops.Sqlite, fields: [:id]
  tool :tally, domain: Roost.Test.Model.Ops.Sqlite, fields: [:id, :n]
  tool :hide, domain: Roost.Test.Model.Ops.Sqlite, fields: [:id]

  def scope(conn), do: conn.assigns.scope
  def error(%RuntimeError{message: "nine"}, _scope), do: %{error: :too_many, retry_after: 5}
  def error(_, _scope), do: nil
end

defmodule Roost.McpTest.Caller do
  use Roost.Scope
  defstruct [:actor, :tenant, :now]

  fact active?(scope) do
    send(self(), :asked)
    scope.actor == :ann and is_struct(scope.now, DateTime)
  end
end

defmodule Roost.McpTest.Gates do
  use Roost.Domain, repo: Roost.Test.SqliteRepo
  defoperation(one(_scope, _args), allow: scope.active?, returns: :integer, do: {:ok, 1})
  defoperation(two(_scope, _args), allow: scope.active?, returns: :integer, do: {:ok, 2})
  defoperation(three(_scope, _args), allow: scope.active?, returns: :integer, do: {:ok, 3})
end

defmodule Roost.McpTest.Gated do
  use Roost.Mcp, domain: Roost.McpTest.Gates, scope: &__MODULE__.scope/1, name: "Gated"
  def scope(conn), do: conn.assigns.scope

  tool :one
  tool :two
  tool :three
end

defmodule Roost.McpTest do
  use ExUnit.Case, async: false
  import Plug.Test
  alias Roost.McpTest.Tools

  defmodule Local do
    use Roost.Mcp, domain: Roost.McpTest.Gates
    tool :one
  end

  defmodule Flags do
    use Roost.Mcp, domain: Roost.McpTest.Domain
    tool :remove_flag, fields: [:id, :visible, :deleted]
    tool :audit, fields: [:id, :visible, :deleted]
  end

  test "local tools need no HTTP adapter and share the same gate on listing and use" do
    on = %{active?: true}
    off = %{active?: false}
    assert [%{"name" => "one"}] = Local.tools(on)
    assert Local.tools(off) == []
    refute function_exported?(Local, :init, 1)
    refute function_exported?(Local, :call, 2)
    assert {:ok, %{"result" => 1}} = Local.call_tool("one", %{}, on)
    assert {:error, %{"error" => "not_allowed"}} = Local.call_tool("one", %{}, off)
    assert :unknown = Local.call_tool("two", %{}, on)

    for bad <- [false, [], "text", %{atom: 1}, %{1 => "a"}, %{[] => nil}, %__MODULE__.Caller{}] do
      assert {:error, %{"error" => "invalid", "fields" => %{"arguments" => _}}} = Local.call_tool("one", bad, on)
    end
  end

  test "origin checks belong to the HTTP adapter" do
    assert Roost.Test.CompileError.message("use Roost.Mcp, origins: :any") =~ "origins: needs scope:"
  end

  # A domain can be recompiled without the module that exposes its tools.
  defmodule Current do
    def __roost__(:operation, name) do
      op = Roost.McpTest.Gates.__roost__(:operation, name)
      if Process.get(__MODULE__), do: send(self(), {:looked_up, name})
      %{op | returns: Process.get(__MODULE__, :integer)}
    end

    def one(_, _) do
      send(self(), :ran)
      {:ok, 1}
    end
  end

  defmodule Live do
    use Roost.Mcp, domain: Current, scope: &Function.identity/1
    tool :one
    tool :two
  end

  test "a call checks just its declared tool, with the current contract, before running the body" do
    Process.put(Current, :integer)
    assert Live.call_tool("one", %{}, %{active?: true}) == {:ok, %{"result" => 1}}
    assert_received {:looked_up, :one}
    assert_received :ran
    assert Live.call_tool("three", %{}, %{active?: true}) == :unknown
    refute_received {:looked_up, _}

    for type <- [:any, :map] do
      Process.put(Current, type)
      assert_raise ArgumentError, fn -> Live.call_tool("one", %{}, %{active?: true}) end
      refute_received :ran
    end
  end

  setup do
    Roost.Test.DeskSeed.seed(Roost.Test.SqliteRepo)
  end

  defp tool(name), do: Enum.find(Tools.tools(), &(&1["name"] == name))

  # Calls a tool, and holds what it answers to the schema it promised.
  defp call(name, arguments, scope) do
    result = Tools.call_tool(name, arguments, scope)

    with {:ok, value} <- result do
      schema = tool(name)["outputSchema"]

      assert conforms?(JSON.decode!(JSON.encode!(value)), schema),
             "#{name} returned #{inspect(value)} outside #{inspect(schema)}"
    end

    result
  end

  defp conforms?(value, %{"anyOf" => choices}), do: Enum.any?(choices, &conforms?(value, &1))

  defp conforms?(value, schema) do
    types = List.wrap(schema["type"])

    fits? =
      types == [] or
        Enum.any?(types, fn
          "object" -> is_map(value)
          "array" -> is_list(value)
          "string" -> is_binary(value)
          "integer" -> is_integer(value)
          "number" -> is_number(value)
          "boolean" -> is_boolean(value)
          "null" -> value == nil
        end)

    fits? and value == Map.get(schema, "const", value) and value in Map.get(schema, "enum", [value]) and
      contents?(value, schema)
  end

  defp contents?(value, schema) when is_map(value) do
    Map.get(schema, "required", []) -- Map.keys(value) == [] and
      Enum.all?(value, fn {k, v} ->
        field = schema["properties"][k] || schema["additionalProperties"]
        is_map(field) and conforms?(v, field)
      end)
  end

  defp contents?(value, schema) when is_list(value), do: Enum.all?(value, &conforms?(&1, schema["items"]))
  defp contents?(_, _), do: true

  describe "a tool" do
    test "only a delete returning the target can acknowledge its deletion" do
      [remove, audit] = Flags.tools()
      flag = %{"id" => 4, "visible" => false, "deleted" => true}
      gone = Map.delete(flag, "visible")
      assert conforms?(flag, remove["outputSchema"])
      assert conforms?(gone, remove["outputSchema"])
      assert conforms?(%{"result" => [flag]}, audit["outputSchema"])
      refute conforms?(%{"result" => [gone]}, audit["outputSchema"])
    end

    test "a field of a row and a visibility marker keep their own types", c do
      assert {:ok, %{"id" => 4, "visible" => "public"}} = call("label", %{}, c.admin)
      assert {:ok, %{"id" => 4, "visible" => false}} = call("label", %{}, c.agent)
      schema = tool("label")["outputSchema"]
      refute conforms?(%{"visible" => false}, schema)
      refute conforms?(%{"id" => 4, "visible" => true}, schema)
    end

    test "a hard delete answers with just an acknowledgement" do
      assert %{"required" => ["deleted", "id"], "properties" => %{"deleted" => %{"const" => true}}} =
               tool("purge_case")["outputSchema"]

      refute conforms?(%{"id" => 1, "deleted" => false}, tool("purge_case")["outputSchema"])
    end

    test "takes its name, words and hints from the operation" do
      assert %{"title" => "Close a case", "description" => "Closes a case.", "annotations" => hints} =
               tool("close_case")

      assert hints == %{
               "title" => "Close a case",
               "readOnlyHint" => false,
               "destructiveHint" => true,
               "idempotentHint" => true,
               "openWorldHint" => false
             }

      assert %{"title" => "Find Agent", "annotations" => %{"readOnlyHint" => true, "destructiveHint" => false}} =
               tool("find_agent")

      assert %{"destructiveHint" => false, "idempotentHint" => false} = tool("open_case")["annotations"]
      assert %{"destructiveHint" => false, "idempotentHint" => false} = tool("keep")["annotations"]
      assert %{"destructiveHint" => true, "idempotentHint" => false} = tool("put_in")["annotations"]
      assert %{"readOnlyHint" => true, "destructiveHint" => false} = tool("count_days")["annotations"]
      assert %{"destructiveHint" => true, "openWorldHint" => true} = tool("refuse")["annotations"]
    end

    test "takes its arguments from the operation, and no others" do
      assert tool("count_days")["inputSchema"] == %{
               "type" => "object",
               "properties" => %{"days" => %{"type" => "integer", "maximum" => 9, "description" => "How many."}},
               "required" => ["days"],
               "additionalProperties" => false
             }

      assert %{"required" => ["id"], "properties" => %{"id" => _, "subject" => _}} = tool("retitle_case")["inputSchema"]
      assert Map.keys(tool("list_cases")["inputSchema"]["properties"]) == ~w(cursor limit priority sort status)
      assert %{"required" => ["name"]} = tool("find_agent")["inputSchema"]
    end
  end

  describe "a call" do
    test "loading a derived field leaves a list of deletion acknowledgements intact", c do
      id = c.c1.id
      assert {:ok, %{"result" => [%{"id" => ^id, "deleted" => true}]}} = call("discard", %{"id" => id}, c.admin)
    end

    test "reads a list with filters, order and pages, under the caller's rules", c do
      assert {:ok, %{"results" => [a, b], "next_cursor" => next}} = call("list_cases", %{"sort" => "subject"}, c.admin)
      assert [%{"subject" => "crash"}, %{"subject" => "invoice"}] = [a, b]

      assert {:ok, %{"results" => [%{"subject" => "orphan"}, %{"subject" => "refund"}]}} =
               call("list_cases", %{"sort" => "subject", "cursor" => next}, c.admin)

      assert {:ok, %{"results" => rows, "next_cursor" => nil}} = call("list_cases", %{"priority" => "low"}, c.admin)
      assert Enum.map(rows, & &1["subject"]) == ["refund"]
      {:ok, %{"results" => own}} = call("list_cases", nil, c.agent)
      assert own != [] and Enum.all?(own, &(&1["notes"] == nil))
    end

    test "search and lookup take their arguments from the same declaration as the form", c do
      assert %{"required" => ["text"], "properties" => props} = tool("search")["inputSchema"]
      assert props["text"] == %{"type" => "string", "maxLength" => 40, "description" => "Part of a subject."}
      assert Map.keys(props) == ~w(cursor ids limit priority text)
      assert tool("lookup")["inputSchema"]["required"] == ["id", "text"]
      args = %{"text" => "E", "ids" => [c.c1.id, c.c2.id], "limit" => 1}
      assert {:ok, %{"results" => [a], "next_cursor" => next}} = call("search", args, c.agent)
      assert a["subject"] == "refund"
      assert {:ok, %{"results" => [b]}} = call("search", Map.put(args, "cursor", next), c.agent)
      assert b["subject"] == "invoice"
      assert {:ok, %{"results" => [^b]}} = call("search", Map.put(args, "priority", "high"), c.agent)
      assert {:ok, ^a} = call("lookup", %{"id" => c.c1.id, "text" => "re"}, c.agent)
      assert {:error, %{"error" => "not_found"}} = call("lookup", %{"id" => c.c3.id, "text" => "crash"}, c.agent)

      for {name, params} <- [{"search", %{}}, {"lookup", %{"id" => c.c1.id}}] do
        assert {:error, %{"fields" => %{"text" => _}}} = call(name, params, c.agent)
      end
    end

    test "a create can report its outcome alongside the allowed fields" do
      Roost.Test.SqliteRepo.delete_all(Roost.Test.Model.Item, trusted: true)
      scope = %{actor: %{admin: true, level: 1, parent_id: nil}, tenant: 1}
      params = %{"code" => 9, "n" => 2, "k" => 1}
      assert {:ok, %{"outcome" => "written", "result" => row}} = call("keep_args", params, scope)
      assert Map.keys(row) == ["id", "n"]
      assert {:ok, %{"outcome" => "kept", "result" => ^row}} = call("keep_args", Map.put(params, "n", 4), scope)
      assert {:ok, %{"outcome" => "kept", "result" => ^row}} = call("put_less", %{"code" => 9, "n" => 3}, scope)

      assert {:ok, %{"outcome" => "written", "result" => %{"n" => 1}}} =
               call("put_less", %{"code" => 9, "n" => 1}, scope)
    end

    test "an upsert that adds and a nullable conflict key both have effects on retry" do
      Roost.Test.SqliteRepo.delete_all(Roost.Test.Model.Item, trusted: true)
      scope = %{actor: %{admin: true, level: 1, parent_id: nil}, tenant: 1}
      params = %{"code" => 9, "n" => 2, "x" => 4.0}
      assert {:ok, %{"n" => 2}} = call("tally", params, scope)
      assert {:ok, %{"n" => 4}} = call("tally", params, scope)
      assert {:ok, %{"id" => first}} = call("keep", %{"n" => 2}, scope)
      assert {:ok, %{"id" => second}} = call("keep", %{"n" => 2}, scope)
      refute first == second

      for name <- ~w(tally keep put_in hide) do
        refute tool(name)["annotations"]["idempotentHint"], name
      end
    end

    test "says which argument is wrong", c do
      for {arguments, field} <- [
            {%{"statsu" => "open"}, "statsu"},
            {%{"status" => "maybe"}, "status"},
            {%{"sort" => "notes"}, "sort"},
            {%{"limit" => 3}, "limit"},
            {%{"limit" => "2"}, "limit"},
            {%{"cursor" => "x"}, "cursor"}
          ] do
        assert {:error, %{"error" => "invalid", "fields" => fields}} = call("list_cases", arguments, c.admin)
        assert Map.keys(fields) == [field]
      end

      assert {:error, %{"error" => "invalid", "fields" => %{"subject" => ["should be at least 3 character(s)"]}}} =
               call("open_case", %{"subject" => "x"}, c.admin)

      assert {:error, %{"error" => "invalid", "fields" => %{"id" => _}}} = call("close_case", %{}, c.admin)
      assert {:error, %{"error" => "invalid", "fields" => %{"id" => _}}} = call("close_case", %{"id" => [1]}, c.admin)
    end

    test "a tool reuses the fields of the write without another read", c do
      alias Roost.Test.QueryCount
      repo = Roost.Test.SqliteRepo
      {direct, {:ok, _}} = QueryCount.count(repo, fn -> Roost.McpTest.Domain.close_case(c.admin, c.c1.id) end)

      assert {^direct, {:ok, %{"label" => "Ada [high]"}}} =
               QueryCount.count(repo, fn -> call("close_case", %{"id" => c.c2.id}, c.admin) end)

      {direct, {:ok, _}} = QueryCount.count(repo, fn -> Roost.McpTest.Domain.busiest(c.admin, %{}) end)
      assert {^direct, {:ok, _}} = QueryCount.count(repo, fn -> call("busiest", %{}, c.admin) end)
    end

    test "runs reads by key, creates and writes, and shows only the listed fields", c do
      assert {:ok, %{"name" => "Ada", "open_cases" => n} = agent} = call("find_agent", %{"name" => "Ada"}, c.admin)
      assert n == 2 and agent["overloaded?"] == false and agent["badge"] == "Ada (free)" and map_size(agent) == 5
      assert {:error, %{"error" => "not_found"}} = call("find_agent", %{"name" => "Nobody"}, c.admin)

      assert {:ok, %{"id" => id, "subject" => "New case", "label" => "Unassigned [normal]"}} =
               call("open_case", %{"subject" => "New case"}, c.admin)

      assert {:ok, %{"id" => ^id, "subject" => "Renamed"}} =
               call("retitle_case", %{"id" => id, "subject" => "Renamed"}, c.admin)

      assert {:ok, %{"status" => "closed"}} = call("close_case", %{"id" => id}, c.admin)
      assert {:error, %{"error" => "not_allowed"}} = call("close_case", %{"id" => id}, c.admin)
      assert {:ok, %{"id" => ^id, "deleted" => true}} = call("purge_case", %{"id" => id}, c.admin)
    end

    test "runs custom operations, and tells nobody an internal error", c do
      assert {:ok, %{"result" => 3}} = call("count_days", %{"days" => 3}, c.admin)
      assert {:ok, %{"result" => [%{"name" => "Ada", "open_cases" => 2} | _]}} = call("busiest", %{}, c.admin)
      assert {:error, %{"error" => "failed"}} = call("refuse", %{}, c.admin)
      assert {:error, %{"error" => "too_many", "retry_after" => 5}} = call("count_days", %{"days" => 9}, c.admin)
      assert :unknown = call("nothing", %{}, c.admin)
    end

    test "is listed only for a caller the gate lets through", c do
      names = fn scope -> Enum.map(Tools.tools(scope), & &1["name"]) end
      assert "count_days" in names.(c.admin)
      refute "count_days" in names.(c.agent)
      assert "busiest" in names.(c.agent)
      assert {:error, %{"error" => "not_allowed"}} = call("count_days", %{"days" => 3}, c.agent)
    end
  end

  # ------------------------------------------------------------------ protocol

  defp post(scope, message, headers \\ [], server \\ Tools) do
    conn = conn(:post, "/", if(is_binary(message), do: message, else: JSON.encode!(message)))
    conn = Enum.reduce(headers, conn, fn {k, v}, conn -> Plug.Conn.put_req_header(conn, k, v) end)
    conn = conn |> Plug.Conn.assign(:scope, scope) |> server.call([])
    {conn.status, if(conn.resp_body != "", do: JSON.decode!(conn.resp_body))}
  end

  defp request(method, params \\ %{}), do: %{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params}

  test "a client that initializes", c do
    assert {200, %{"id" => 1, "result" => result}} =
             post(c.admin, request("initialize", %{"protocolVersion" => "2025-06-18", "capabilities" => %{}}))

    assert %{"protocolVersion" => "2025-06-18", "serverInfo" => %{"name" => "Desk", "version" => "1"}} = result
    assert result["instructions"] == "Be kind."
    assert {202, nil} = post(c.admin, %{"jsonrpc" => "2.0", "method" => "notifications/initialized"})

    assert {200, %{"result" => %{"protocolVersion" => "2025-11-25"}}} =
             post(c.admin, request("initialize", %{"protocolVersion" => "1999-01-01"}))

    headers = [{"mcp-protocol-version", "2025-06-18"}]
    assert {200, %{"result" => %{"tools" => [_ | _]}}} = post(c.admin, request("tools/list"), headers)
    assert {200, %{"result" => %{}}} = post(c.admin, request("ping"), headers)

    assert {200, %{"result" => %{"structuredContent" => %{"result" => 3} = found, "content" => [%{"text" => text}]}}} =
             post(c.admin, request("tools/call", %{"name" => "count_days", "arguments" => %{"days" => 3}}), headers)

    assert JSON.decode!(text) == found

    assert {200, %{"result" => %{"isError" => true, "structuredContent" => %{"error" => "not_allowed"}}}} =
             post(c.agent, request("tools/call", %{"name" => "count_days", "arguments" => %{"days" => 3}}), headers)

    assert {200, %{"error" => %{"code" => -32_602}}} = post(c.admin, request("tools/call", %{"name" => "nope"}))
    assert {200, %{"error" => %{"code" => -32_601}}} = post(c.admin, request("resources/list"))
  end

  test "a client that declares its version in every request", c do
    meta = %{
      "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
      "io.modelcontextprotocol/clientCapabilities" => %{}
    }

    ask = fn method, params, headers ->
      headers = Map.merge(%{"mcp-protocol-version" => "2026-07-28", "mcp-method" => method}, headers)
      post(c.admin, request(method, Map.put(params, "_meta", meta)), Enum.reject(headers, &(elem(&1, 1) == nil)))
    end

    assert {200, %{"result" => %{"supportedVersions" => ["2026-07-28" | _], "resultType" => "complete"} = found}} =
             ask.("server/discover", %{}, %{})

    assert found["_meta"]["io.modelcontextprotocol/serverInfo"]["name"] == "Desk"
    assert {200, %{"result" => %{"tools" => _, "ttlMs" => _}}} = ask.("tools/list", %{}, %{})

    call = %{"name" => "count_days", "arguments" => %{"days" => 3}}

    assert {200, %{"result" => %{"structuredContent" => %{"result" => 3}, "resultType" => "complete"}}} =
             ask.("tools/call", call, %{"mcp-name" => "count_days"})

    encoded = "=?base64?" <> Base.encode64("count_days") <> "?="
    assert {200, %{"result" => _}} = ask.("tools/call", call, %{"mcp-name" => encoded})
    assert {400, %{"error" => %{"code" => -32_020}}} = ask.("tools/call", call, %{"mcp-name" => "busiest"})
    assert {400, %{"error" => %{"code" => -32_020}}} = ask.("tools/call", call, %{})
    assert {400, %{"error" => %{"code" => -32_020}}} = ask.("tools/list", %{}, %{"mcp-method" => nil})
    assert {404, %{"error" => %{"code" => -32_601}}} = ask.("initialize", %{}, %{})
  end

  test "what is not a request", c do
    assert {400, %{"error" => %{"code" => -32_700}}} = post(c.admin, "{")
    assert {400, %{"error" => %{"code" => -32_600}}} = post(c.admin, [])
    assert {400, %{"error" => %{"code" => -32_600}}} = post(c.admin, %{"method" => "ping", "id" => 1})

    assert {400, %{"error" => %{"code" => -32_600}}} =
             post(c.admin, %{"jsonrpc" => "2.0", "method" => "ping", "id" => nil})

    assert {202, nil} = post(c.admin, %{"jsonrpc" => "2.0", "id" => 1, "result" => %{}})

    assert {400, %{"error" => %{"code" => -32_022, "data" => %{"supported" => _}}}} =
             post(c.admin, request("tools/list"), [{"mcp-protocol-version", "2024-11-05"}])

    assert {400, %{"error" => %{"code" => -32_602}}} = post(c.admin, %{request("tools/call") | "params" => [1]})
    assert %{status: 405} = conn(:get, "/") |> Tools.call([])
  end

  test "a browser may come from this machine or a listed origin", c do
    assert {403, _} = post(c.admin, request("ping"), [{"origin", "https://evil.test"}])
    assert {200, _} = post(c.admin, request("ping"), [{"origin", "https://desk.test"}])
    assert {200, _} = post(c.admin, request("ping"), [{"origin", "http://localhost:4000"}])
  end

  test "a server whose callers all bring a token may take any origin", c do
    assert {200, _} = post(c.admin, request("ping"), [{"origin", "https://evil.test"}], Roost.McpTest.Anywhere)
  end

  test "a list and a call both set the clock and ask once for a shared fact" do
    scope = %Roost.McpTest.Caller{actor: :ann}
    tools = Roost.McpTest.Gated.tools(scope)
    assert length(tools) == 3
    assert_received :asked
    refute_received :asked

    assert {200, %{"result" => %{"tools" => ^tools}}} = post(scope, request("tools/list"), [], Roost.McpTest.Gated)
    assert_received :asked
    refute_received :asked

    assert {:ok, _} = Roost.McpTest.Gated.call_tool("two", %{}, scope)
    assert_received :asked
    refute_received :asked
  end

  # -------------------------------------------------------------- declarations

  test "a tool that could not work does not compile" do
    for {line, message} <- [
          {"tool :limited, fields: [:id]", "an argument cannot be named limit"},
          {"tool :by_id, fields: [:id]", "id names the row"},
          {"tool :search, domain: Roost.Test.Search.Sqlite, fields: [:id], filter: [:text]",
           "both an argument and a field filter"},
          {"tool :nothing", "has no operation nothing"},
          {"tool :close_case", "needs fields:"},
          {"tool :close_case, fields: [:nope]", "has no field :nope"},
          {"tool :busiest, fields: [:name, :overloaded?]", "load: [:overloaded?]"},
          {"tool :retitle_case, fields: [:id, :label]", "load: [:label]"},
          {"tool :close_case, fields: [:id], filter: [:status]", "are not options of this kind"},
          {"tool :count_days, fields: [:id]", "are not options of this kind"},
          {"tool :grouped, fields: [:id]", "are not options of this kind"},
          {"tool :count_days, read_only: 1", "read_only: is a boolean"},
          {"tool :count_days\ntool :count_days", "offers count_days twice"},
          {"tool :purge_case, fields: [:subject]", "are not options of this kind"},
          {"tool :remove_flag, fields: [:visible, :id]", "indistinguishable"},
          {"tool :remove_flag, fields: [:id, :deleted]", "indistinguishable"},
          {"tool :purge_cases, domain: Roost.Test.Desk.Sqlite", "target: :many"},
          {"tool :probe, domain: Roost.Test.Desk.Sqlite", "needs returns:"},
          {"tool :list_cases, domain: Roost.Test.Desk.Sqlite, fields: [:id], sort: [:hours_left]",
           "computed in Elixir"},
          {"tool :list_cases, domain: Roost.Test.Desk.Sqlite, fields: [:id], sort: [:notes]", "cursor includes notes"},
          {"tool :list_cases, domain: Roost.Test.Desk.Sqlite, fields: [:subject]", "cursor includes id"},
          {"tool :ranked, fields: [:id]", "cursor includes notes"},
          {"tool :x, domain: String", "is not a Roost domain"}
        ] do
      assert Roost.Test.CompileError.message(
               "use Roost.Mcp, domain: Roost.McpTest.Domain, scope: &Function.identity/1\n" <> line
             ) =~ message
    end
  end
end
