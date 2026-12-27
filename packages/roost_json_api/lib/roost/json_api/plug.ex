defmodule Roost.JsonApi.Plug do
  @moduledoc false
  import Plug.Conn
  alias Roost.JsonApi

  def call(api, conn) do
    conn = fetch_query_params(conn)

    {media, {status, doc}, conn} =
      case body(conn) do
        {:ok, body, conn} ->
          request = %{
            method: conn.method,
            path: conn.path_info,
            base_path: conn.script_name,
            query: conn.query_params,
            body: body,
            conn: conn
          }

          {media, reply} = JsonApi.response(api, request)
          {media, reply, conn}

        {:error, status, detail, conn} ->
          {JsonApi.media_type(:error), JsonApi.error(status, :bad_request, detail), conn}
      end

    conn
    |> put_resp_content_type(media, nil)
    |> send_resp(status, JSON.encode!(doc))
  end

  @with_body ["POST", "PATCH", "PUT", "DELETE"]

  defp body(%{method: method, body_params: %Plug.Conn.Unfetched{}} = conn) when method in @with_body do
    case read_body(conn) do
      {:ok, "", conn} -> {:ok, nil, conn}
      {:ok, raw, conn} -> decode(raw, conn)
      {:more, _, conn} -> {:error, 413, "the body is too large", conn}
      {:error, _} -> {:error, 400, "the body could not be read", conn}
    end
  end

  defp body(%{method: method} = conn) when method in @with_body, do: {:ok, conn.body_params, conn}
  defp body(conn), do: {:ok, nil, conn}

  defp decode(raw, conn) do
    case JSON.decode(raw) do
      {:ok, body} -> {:ok, body, conn}
      {:error, _} -> {:error, 400, "the body is not valid JSON", conn}
    end
  end
end
