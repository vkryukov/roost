# The tutorial’s opening example and the Helpdesk code quoted on both pages.
defmodule Helpdesk.TutorialTest do
  use Helpdesk.DataCase, async: false

  @page Path.expand("../../../../docs/tutorial.html", __DIR__)
  @comparison Path.expand("../../../../docs/comparison.html", __DIR__)
  @external_resource @page
  @external_resource @comparison

  test "the opening example: four people, three questions", c do
    dee = %{c.ann_scope | actor: %{id: c.dee.id, role: :rep, team: "billing"}}
    subjects = fn scope -> Enum.map(Support.list_tickets(scope, order_by: [:subject]), & &1.subject) end
    billing = ["Invoice is wrong", "Low and late", "Old and closed", "Printer on fire"]

    assert {:ok, %Ticket{internal_notes: "vip customer"}} = Support.get_ticket(c.admin, c.t1.id)
    assert {:ok, %Ticket{internal_notes: nil}} = Support.get_ticket(c.ann_scope, c.t1.id)
    assert {:ok, %Ticket{internal_notes: nil}} = Support.get_ticket(dee, c.t1.id)
    assert {:error, :not_found} = Support.get_ticket(c.bob_scope, c.t1.id)

    assert subjects.(c.admin) == Enum.sort(["App crashes", "Orphan" | billing])
    assert subjects.(c.ann_scope) == billing
    assert subjects.(dee) == billing
    assert subjects.(c.bob_scope) == ["App crashes"]

    assert {:error, :not_found} = Support.close_ticket(c.bob_scope, c.t1.id)
    assert {:error, :not_allowed} = Support.close_ticket(dee, c.t1.id)
    assert {:ok, %Ticket{status: :closed}} = Support.close_ticket(c.ann_scope, c.t1.id)
    assert {:ok, %Ticket{status: :closed}} = Support.close_ticket(c.admin, c.t2.id)
  end

  test "open tickets, as each caller counts them", c do
    open = fn scope ->
      for r <- Support.list_representatives(scope, load: [:open_tickets]), r.name in ["Ann", "Bob"], into: %{} do
        {r.name, r.open_tickets}
      end
    end

    assert open.(c.admin) == %{"Ann" => 3, "Bob" => 1}
    assert open.(c.ann_scope) == %{"Ann" => 3, "Bob" => 0}
    assert open.(c.bob_scope) == %{"Ann" => 0, "Bob" => 1}
  end

  # What the opening shows as coming from the domain, against what does.
  test "the opening's API answer, tool and migration are the real ones", c do
    conn =
      Plug.Test.conn(:patch, "/tickets/#{c.t1.id}/close", "")
      |> Plug.Conn.assign(:current_scope, c.ann_scope)
      |> HelpdeskWeb.Api.call([])

    assert conn.status == 200
    answer = JSON.decode!(conn.resp_body)
    shown = shown("http") |> String.split("\n\n") |> Enum.at(1) |> JSON.decode!()
    assert keys(shown) == keys(answer)
    assert answer["data"]["attributes"]["status"] == shown["data"]["attributes"]["status"]

    tool = Enum.find(HelpdeskWeb.Tools.tools(), &(&1["name"] == "close_ticket"))
    assert within?(JSON.decode!(shown("tool")), tool)
    assert {:ok, %{"status" => "closed"}} = HelpdeskWeb.Tools.call_tool("close_ticket", %{"id" => c.t2.id}, c.ann_scope)

    # A database without the tables. The sandbox brings them back.
    for table <- ~w(audit_entries tickets representatives), do: Repo.query!("DROP TABLE #{table}")
    plan = Roost.Migration.plan(Repo, [Ticket, Representative])
    source = plan.changes |> Roost.Migration.source(X) |> IO.iodata_to_binary() |> squash()
    ["$ mix roost.gen.migration " <> _, "" | lines] = String.split(shown("migration"), "\n")
    for line <- lines, line = squash(line), line not in ["", "..."], do: assert(source =~ line)
  end

  defp shown(name) do
    [_, html] = Regex.run(~r/<pre data-shows="#{name}">(.*?)<\/pre>/s, File.read!(@page))
    unescape(html)
  end

  defp keys(%{} = map), do: Map.new(map, fn {k, v} -> {k, keys(v)} end)
  defp keys(_), do: nil

  defp within?(%{} = part, %{} = whole), do: Enum.all?(part, fn {k, v} -> within?(v, whole[k]) end)
  defp within?(part, whole), do: part == whole

  test "the form and the generated client use the declared inputs", c do
    form = Support.changeset(:import_ticket, c.admin, %{"subject" => "x"})
    assert Enum.sort(Keyword.keys(form.errors)) == [:source_id, :subject]
    schema = Roost.Json.input(Roost.Manifest.operation!(Support, :search_tickets))
    assert schema["properties"]["text"]["maxLength"] == 80
  end

  # A block names its file in data-from. It may leave lines out, with or without a "# ..." in their place,
  # but each line it shows is there.
  test "quoted code comes from Helpdesk" do
    check_excerpts(@page, 33)
    check_excerpts(@comparison, 8)
  end

  defp check_excerpts(page, minimum) do
    blocks = Regex.scan(~r/<pre class="ex"[^>]* data-from="([^"]+)">(.*?)<\/pre>/s, File.read!(page))
    assert length(blocks) >= minimum

    for [_, path, html] <- blocks do
      source = path |> File.read!() |> squash()

      for line <- html |> unescape() |> String.split("\n"),
          line = squash(line),
          line != "" and not String.starts_with?(line, "# ...") do
        assert String.contains?(source, line), "#{path} has no line like: #{line}"
      end
    end
  end

  defp squash(text), do: text |> String.replace(~r/\s+/, " ") |> String.trim()

  defp unescape(html) do
    Enum.reduce([{"&lt;", "<"}, {"&gt;", ">"}, {"&amp;", "&"}], html, fn {a, b}, s -> String.replace(s, a, b) end)
  end
end
