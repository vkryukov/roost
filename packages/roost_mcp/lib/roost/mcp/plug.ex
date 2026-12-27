if Code.ensure_loaded?(Plug.Conn) do
  defmodule Roost.Mcp.Plug do
    @moduledoc false
    # One endpoint: a message is a POST, and its answer the body of the response.
    import Plug.Conn
    alias Roost.Mcp.Protocol

    def call(server, conn) do
      cond do
        not origin?(server, conn) -> send_json(conn, Protocol.error(403, nil, -32_600, "origin not allowed"))
        # There is no stream to open with a GET and no session to end with a DELETE.
        conn.method != "POST" -> conn |> put_resp_header("allow", "POST") |> send_resp(405, "") |> halt()
        true -> post(server, conn)
      end
    end

    defp post(server, conn) do
      case body(conn) do
        {:ok, message, conn} ->
          headers =
            for name <- ["mcp-protocol-version", "mcp-method", "mcp-name"],
                [value | _] <- [get_req_header(conn, name)],
                into: %{},
                do: {name, String.trim(value)}

          send_json(conn, server.handle(message, server.__roost_mcp__(:scope, conn), headers))

        {:error, status, code, text, conn} ->
          send_json(conn, Protocol.error(status, nil, code, text))
      end
    end

    defp body(%{body_params: %Plug.Conn.Unfetched{}} = conn) do
      case read_body(conn) do
        {:ok, raw, conn} ->
          case JSON.decode(raw) do
            {:ok, message} -> {:ok, message, conn}
            {:error, _} -> {:error, 400, -32_700, "the body is not valid JSON", conn}
          end

        {:more, _, conn} ->
          {:error, 413, -32_600, "the body is too large", conn}

        {:error, _} ->
          {:error, 400, -32_600, "the body could not be read", conn}
      end
    end

    # Plug.Parsers puts a body that is not an object under this key.
    defp body(%{body_params: %{"_json" => message}} = conn), do: {:ok, message, conn}
    defp body(conn), do: {:ok, conn.body_params, conn}

    # A page on another site can make a browser post here, so a browser's request says where it is from. The
    # Host header proves nothing, because under DNS rebinding it is the attacker's name too.
    defp origin?(server, conn), do: server.__roost_mcp__(:origins) == :any or allowed?(server, conn)

    defp allowed?(server, conn) do
      case get_req_header(conn, "origin") do
        [] ->
          true

        [origin] ->
          origin in server.__roost_mcp__(:origins) or URI.parse(origin).host in ["localhost", "127.0.0.1", "::1"]

        _ ->
          false
      end
    end

    defp send_json(conn, {status, nil}), do: conn |> send_resp(status, "") |> halt()

    defp send_json(conn, {status, body}),
      do: conn |> put_resp_content_type("application/json") |> send_resp(status, JSON.encode!(body)) |> halt()
  end
end
