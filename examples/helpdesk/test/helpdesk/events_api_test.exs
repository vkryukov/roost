# Events and surfaces
defmodule Helpdesk.EventsApiTest do
  use Helpdesk.DataCase, async: true
  import Plug.Test

  describe "events" do
    setup c do
      Phoenix.PubSub.subscribe(Helpdesk.PubSub, "tickets:#{c.tenant}")
      :ok
    end

    test "subscribers hear about a close after it commits, with no ids or fields", c do
      {:ok, _} = Support.close_ticket(c.ann_scope, c.t1)
      assert_receive :tickets_changed
    end

    test "an escalation is an update event", c do
      {:ok, _} = Support.escalate_ticket(c.ann_scope, c.t1, %{reason: "Customer is blocked"})
      assert_receive :tickets_changed
    end

    test "nothing is broadcast when the transaction rolls back", c do
      assert {:error, :undo} =
               Support.transact(fn ->
                 {:ok, _} = Support.close_ticket(c.ann_scope, c.t1)
                 {:error, :undo}
               end)

      refute_receive :tickets_changed, 50
    end

    test "delivered once the outermost domain transaction commits", c do
      assert {:ok, :done} =
               Support.transact(fn ->
                 {:ok, _} = Support.close_ticket(c.ann_scope, c.t1)
                 refute_received :tickets_changed
                 {:ok, :done}
               end)

      assert_receive :tickets_changed
    end

    test "an Ecto.Multi run by the Repo releases broadcasts and wake-ups together", c do
      multi =
        Ecto.Multi.new()
        |> Ecto.Multi.run(:ticket, fn _, _ -> Support.close_ticket(c.ann_scope, c.t1) end)
        |> Ecto.Multi.run(:wake, fn repo, _ ->
          repo.after_commit(fn -> send(self(), :refresh) end)
          refute_received :tickets_changed
          refute_received :refresh
          {:ok, :scheduled}
        end)

      cancelled = Ecto.Multi.run(multi, :last, fn _, _ -> {:error, :stop} end)
      assert {:error, :last, :stop, _} = Repo.transact(cancelled)
      refute_received :tickets_changed
      refute_received :refresh

      assert {:ok, %{ticket: %Ticket{status: :closed}}} = Repo.transact(multi)
      assert_receive :tickets_changed
      assert_receive :refresh
    end
  end

  describe "the manifest" do
    test "each operation with its kind, schema, target, arguments and accepted fields" do
      m = Roost.manifest(Support)
      open = Roost.Manifest.operation(m, :open_ticket)

      assert %{kind: :create, schema: Ticket} = open

      assert [
               %{name: :subject, type: :string, required: true, constraints: [min_length: 3]},
               %{name: :priority, type: {:enum, [:low, :normal, :high, :urgent]}}
             ] = open.accept

      assert %{kind: :update, target: :one, args: [%{name: :reason, required: true, constraints: [min_length: 10]}]} =
               Roost.Manifest.operation(m, :escalate_ticket)

      assert %{
               kind: :update,
               target: :one,
               args: [%{name: :representative_id, type: Ecto.UUID}, %{name: :expected_version}]
             } =
               Roost.Manifest.operation(m, :assign_ticket)

      assert %{transition: %{field: :status, from: [:open], to: :closed}} = Roost.Manifest.operation(m, :close_ticket)
      assert m.schemas[Ticket].hidden == [:internal_notes]
    end
  end

  describe "the JSON:API surface" do
    defp call(method, path, scope, body \\ nil) do
      conn =
        conn(method, path, body && JSON.encode!(body))
        |> Plug.Conn.put_req_header("content-type", "application/vnd.api+json")
        |> Plug.Conn.assign(:current_scope, scope)
        |> HelpdeskWeb.Api.call([])

      expected = if path == "/reports/teams", do: "application/json", else: "application/vnd.api+json"
      assert Plug.Conn.get_resp_header(conn, "content-type") == [expected]
      {conn.status, JSON.decode!(conn.resp_body)}
    end

    test "the assistant's cursor contains only values it can already see", c do
      assert {:ok, %{"results" => [result], "next_cursor" => cursor}} =
               Helpdesk.Finder.call_tool("search_tickets", %{"text" => "o", "limit" => 1}, c.ann_scope)

      assert cursor |> Base.url_decode64!(padding: false) |> JSON.decode!() == [result["subject"], result["id"]]
    end

    test "one search supplies a form, a context call, an HTTP filter and a local agent tool", c do
      alias Helpdesk.Finder

      form =
        Support.changeset(:search_tickets, c.ann_scope, %{"text" => "PRINT"})
        |> Phoenix.HTML.FormData.to_form(as: :search)

      assert form[:text].value == "PRINT"
      assert {:ok, [ticket]} = Support.search_tickets(c.ann_scope, form.params)
      assert ticket.id == c.t1.id

      {200, %{"data" => [hit]}} = call(:get, "/tickets/search?filter[text]=PRINT&filter[status]=open", c.ann_scope)
      assert hit["id"] == ticket.id

      assert [%{name: name, description: "Finds tickets by subject.", parameters: schema}] =
               Finder.functions(c.ann_scope)

      assert name == "search_tickets"
      assert schema["required"] == ["text"]
      assert schema["properties"]["text"]["maxLength"] == 80
      assert schema["properties"]["limit"]["maximum"] == 5
      refute Map.has_key?(schema["properties"], "scope")
      assert {:ok, %{"results" => [result]}} = Finder.call_tool(name, form.params, c.ann_scope)
      assert result == Map.put(hit["attributes"], "id", hit["id"])
      assert {:ok, %{"results" => []}} = Finder.call_tool(name, form.params, c.bob_scope)
      assert {:error, %{"fields" => %{"text" => _}}} = Finder.call_tool(name, %{}, c.ann_scope)

      for {field, value} <- [{"scope", c.admin}, {"limit", 6}] do
        args = Map.put(form.params, field, value)
        assert {:error, %{"fields" => %{^field => _}}} = Finder.call_tool(name, args, c.bob_scope)
      end

      assert :unknown = Finder.call_tool("close_ticket", %{"id" => ticket.id}, c.ann_scope)
      assert {:ok, %{"results" => [^result]}} = HelpdeskWeb.Tools.call_tool(name, form.params, c.ann_scope)
    end

    test "one Ecto report supplies HTTP, a tool and their result schemas", c do
      alias HelpdeskWeb.{Api, Tools}

      {200, [%{"team" => "tech", "tickets" => 1} = tech] = visible} = call(:get, "/reports/teams", c.bob_scope)
      assert Decimal.equal?(Decimal.new(tech["average_sla_hours"]), 24)
      assert {:ok, %{"result" => ^visible}} = Tools.call_tool("team_report", %{}, c.bob_scope)
      assert {:ok, %{"result" => [%{"team" => "billing"}, ^tech]}} = Tools.call_tool("team_report", %{}, c.admin)

      report = Enum.find(Tools.tools(c.bob_scope), &(&1["name"] == "team_report"))
      schema = report["outputSchema"]["properties"]["result"]
      assert schema["items"]["properties"]["average_sla_hours"]["format"] == "decimal"
      doc = Api.openapi()
      path = doc["paths"]["/reports/teams"]["get"]
      response = path["responses"]["200"]["content"]["application/json"]["schema"]
      assert response == %{"$ref" => "#/components/schemas/TeamReport"}
      assert doc["components"]["schemas"]["TeamReport"] == schema
    end

    test "list with allowlisted filters and sorts", c do
      # An enum sorts as its stored string: "high" before "low".
      {200, doc} = call(:get, "/tickets?filter[overdue?]=true&sort=priority", c.admin)
      assert [%{"type" => "tickets", "id" => id, "attributes" => attrs}, _] = doc["data"]
      assert id == c.t1.id
      assert attrs == %{"subject" => "Printer on fire", "status" => "open", "priority" => "high", "overdue?" => true}

      {200, doc} =
        call(:get, "/tickets?filter[status]=open&filter[priority][in][]=low&filter[priority][in][]=urgent", c.ann_scope)

      assert Enum.map(doc["data"], & &1["attributes"]["subject"]) |> Enum.sort() == ["Invoice is wrong", "Low and late"]
    end

    test "nothing is served by default", c do
      assert {400, _} = call(:get, "/tickets?filter[internal_notes]=vip", c.admin)
      assert {400, _} = call(:get, "/tickets?sort=inserted_at", c.admin)
      assert {400, _} = call(:get, "/tickets?page[limit]=101", c.admin)
      assert {404, _} = call(:get, "/representatives", c.admin)
      assert {404, _} = call(:patch, "/tickets/#{c.t1.id}/bump", c.admin)
    end

    test "pages follow the next link", c do
      {200, first} = call(:get, "/tickets?sort=priority&page[limit]=4", c.admin)
      assert length(first["data"]) == 4
      {200, rest} = call(:get, first["links"]["next"], c.admin)
      assert length(rest["data"]) == 2
      assert rest["links"] == %{"next" => nil}
    end

    test "close a ticket over the API", c do
      {200, %{"data" => %{"attributes" => attrs}}} = call(:patch, "/tickets/#{c.t1.id}/close", c.ann_scope)
      assert attrs["status"] == "closed"
      assert attrs["closed_at"] == DateTime.to_iso8601(c.now)
      assert {403, _} = call(:patch, "/tickets/#{c.t1.id}/close", c.ann_scope)
      assert {404, _} = call(:patch, "/tickets/#{c.t3.id}/close", c.ann_scope)
    end

    test "open a ticket, with input errors as JSON:API errors", c do
      {201, %{"data" => %{"attributes" => attrs}}} =
        call(:post, "/tickets", c.admin, %{
          data: %{attributes: %{subject: "From the API", priority: "high"}}
        })

      assert %{"subject" => "From the API", "priority" => "high", "assignee_label" => "Unassigned [high]"} = attrs
      refute Map.has_key?(attrs, "overdue?")

      {422, %{"errors" => [%{"source" => %{"pointer" => "/data/attributes/subject"}}]}} =
        call(:post, "/tickets", c.admin, %{data: %{attributes: %{subject: "x"}}})
    end

    test "one ticket, masked and with a field computed in Elixir", c do
      {200, %{"data" => %{"attributes" => attrs}}} = call(:get, "/tickets/#{c.t1.id}", c.ann_scope)
      assert attrs["internal_notes"] == nil
      assert attrs["hours_to_breach"] == -24

      {200, %{"data" => %{"attributes" => %{"internal_notes" => "vip customer"}}}} =
        call(:get, "/tickets/#{c.t1.id}", c.admin)
    end

    test "the OpenAPI document is generated from the manifest" do
      doc = HelpdeskWeb.Api.openapi()
      assert doc["paths"]["/tickets"]["get"]["operationId"] == "list_tickets"

      assert %{"enum" => ["open", "closed"]} =
               Enum.find(doc["paths"]["/tickets"]["get"]["parameters"], &(&1["name"] == "filter[status]"))["schema"]

      assert doc["paths"]["/tickets/{id}/close"]["patch"]
    end
  end
end
