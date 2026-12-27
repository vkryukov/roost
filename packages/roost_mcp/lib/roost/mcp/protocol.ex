defmodule Roost.Mcp.Protocol do
  @moduledoc """
  The messages of the Model Context Protocol that a server of tools answers.

  Two generations of the protocol share one endpoint. Revisions up to 2025-11-25 open with `initialize`,
  which settles the version. Revision 2026-07-28 has no opening: every request says its version and the
  client's capabilities under `_meta`, repeats the version and the method in headers, and may ask
  `server/discover` what the server offers. Neither needs a session here, so none is kept.
  """

  @declared ["2026-07-28"]
  @opened ["2025-11-25", "2025-06-18", "2025-03-26"]
  @versions @declared ++ @opened

  @version_key "io.modelcontextprotocol/protocolVersion"
  @client_key "io.modelcontextprotocol/clientCapabilities"
  @server_key "io.modelcontextprotocol/serverInfo"

  @doc "The revisions this server speaks, newest first."
  def versions, do: @versions

  @doc """
  Answers one message: `{http_status, map}`, or `{202, nil}` when it asks for no answer. `headers` maps
  lower-case names to values; only `mcp-protocol-version`, `mcp-method` and `mcp-name` are read.
  """
  def handle(server, message, scope, headers \\ %{})

  def handle(server, %{"jsonrpc" => "2.0", "method" => method} = message, scope, headers) when is_binary(method) do
    params = message["params"]
    id = message["id"]
    declared = is_map(params) && is_map(params["_meta"]) && params["_meta"][@version_key]
    header = headers["mcp-protocol-version"]
    # A dated revision sorts by its date.
    new? = is_binary(declared) or (method != "initialize" and is_binary(header) and header in @declared)

    cond do
      # A notification, or one of the client's cancellations: nothing here waits or runs on.
      not is_map_key(message, "id") ->
        {202, nil}

      not (is_binary(id) or is_number(id)) ->
        error(400, nil, -32_600, "id must be a string or a number")

      params != nil and not is_map(params) ->
        error(400, id, -32_602, "params must be an object")

      new? ->
        declared(server, method, id, params || %{}, scope, headers)

      header != nil and header not in @opened and method != "initialize" ->
        unsupported(id, header)

      true ->
        opened(server, method, id, params || %{}, scope)
    end
  end

  # A response to a request the server never made.
  def handle(_server, %{"jsonrpc" => "2.0", "id" => _} = message, _scope, _headers)
      when is_map_key(message, "result") or is_map_key(message, "error"),
      do: {202, nil}

  def handle(_server, list, _scope, _headers) when is_list(list),
    do: error(400, nil, -32_600, "batches are not supported")

  def handle(_server, _message, _scope, _headers), do: error(400, nil, -32_600, "expected a JSON-RPC 2.0 request")

  # ------------------------------------------------- revisions that initialize

  defp opened(server, "initialize", id, params, _scope) do
    version = if params["protocolVersion"] in @opened, do: params["protocolVersion"], else: hd(@opened)

    %{"protocolVersion" => version, "capabilities" => capabilities(), "serverInfo" => info(server)}
    |> instructions(server)
    |> ok(id)
  end

  defp opened(_server, "ping", id, _params, _scope), do: ok(%{}, id)
  defp opened(server, "tools/list", id, _params, scope), do: ok(%{"tools" => server.tools(scope)}, id)
  defp opened(server, "tools/call", id, params, scope), do: call(server, id, params, scope, & &1)
  defp opened(_server, method, id, _params, _scope), do: error(200, id, -32_601, "method not found: #{method}")

  # ---------------------------------------- the revision that declares itself

  defp declared(server, method, id, params, scope, headers) do
    meta = params["_meta"]
    version = is_map(meta) && meta[@version_key]

    cond do
      not is_binary(version) or not is_map(meta[@client_key]) ->
        error(400, id, -32_602, "_meta needs #{@version_key} and #{@client_key}")

      why = mismatch(method, params, version, headers) ->
        error(400, id, -32_020, why)

      version not in @declared ->
        unsupported(id, version)

      true ->
        answer_declared(server, method, id, params, scope)
    end
  end

  defp answer_declared(server, "server/discover", id, _params, _scope) do
    %{"supportedVersions" => @versions, "capabilities" => capabilities()}
    |> instructions(server)
    |> cached()
    |> complete(server)
    |> ok(id)
  end

  defp answer_declared(server, "tools/list", id, _params, scope),
    do: %{"tools" => server.tools(scope)} |> cached() |> complete(server) |> ok(id)

  defp answer_declared(server, "tools/call", id, params, scope),
    do: call(server, id, params, scope, &complete(&1, server))

  defp answer_declared(_server, method, id, _params, _scope),
    do: error(404, id, -32_601, "method not found: #{method}. Supported versions: #{Enum.join(@versions, ", ")}")

  # What a proxy routes by must be what the server runs.
  defp mismatch(method, params, version, headers) do
    named = if method == "tools/call", do: [{"mcp-name", params["name"]}], else: []

    Enum.find_value([{"mcp-protocol-version", version}, {"mcp-method", method} | named], fn {header, value} ->
      case decoded(headers[header]) do
        nil -> "the #{header} header is missing"
        ^value -> nil
        other -> "the #{header} header says #{inspect(other)} and the body #{inspect(value)}"
      end
    end)
  end

  # A value that is not plain ASCII travels as =?base64?...?=.
  defp decoded("=?base64?" <> rest) do
    with true <- String.ends_with?(rest, "?="),
         {:ok, value} <- rest |> String.replace_suffix("?=", "") |> Base.decode64() do
      value
    else
      _ -> :invalid
    end
  end

  defp decoded(value), do: value

  defp cached(result), do: Map.merge(result, %{"ttlMs" => 60_000, "cacheScope" => "private"})

  defp complete(result, server),
    do: Map.merge(result, %{"resultType" => "complete", "_meta" => %{@server_key => info(server)}})

  # -------------------------------------------------------------------- shared

  defp call(server, id, params, scope, finish) do
    arguments = params["arguments"]

    cond do
      not is_binary(params["name"]) ->
        error(400, id, -32_602, "name must be a string")

      arguments != nil and not is_map(arguments) ->
        error(400, id, -32_602, "arguments must be an object")

      true ->
        case server.call_tool(params["name"], arguments, scope) do
          {:ok, result} -> result |> content() |> finish.() |> ok(id)
          {:error, error} -> error |> content() |> Map.put("isError", true) |> finish.() |> ok(id)
          :unknown -> error(200, id, -32_602, "unknown tool: #{params["name"]}")
        end
    end
  end

  # A client that does not read structured results reads the same thing as text.
  defp content(result),
    do: %{
      "content" => [%{"type" => "text", "text" => JSON.encode!(result)}],
      "structuredContent" => result,
      "isError" => false
    }

  defp capabilities, do: %{"tools" => %{"listChanged" => false}}
  defp info(server), do: %{"name" => server.__roost_mcp__(:name), "version" => server.__roost_mcp__(:version)}

  defp instructions(result, server) do
    case server.__roost_mcp__(:instructions) do
      nil -> result
      fun when is_function(fun, 0) -> Map.put(result, "instructions", fun.())
      text -> Map.put(result, "instructions", text)
    end
  end

  defp unsupported(id, version) do
    data = %{"supported" => @versions, "requested" => version}
    {status, body} = error(400, id, -32_022, "unsupported protocol version: #{version}")
    {status, put_in(body, ["error", "data"], data)}
  end

  defp ok(result, id), do: {200, %{"jsonrpc" => "2.0", "id" => id, "result" => result}}

  @doc false
  def error(status, id, code, text),
    do: {status, %{"jsonrpc" => "2.0", "id" => id, "error" => %{"code" => code, "message" => text}}}
end
