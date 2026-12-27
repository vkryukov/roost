# From examples/helpdesk: MIX_ENV=test mix run --no-start ../../bench/dispatch.exs
# Count dispatch work without a database or a network. Invalid calls stop at input validation.
alias HelpdeskWeb.{Api, Tools}
scope = %{actor: %{role: :admin}, tenant: Ecto.UUID.generate()}

request = %{
  method: "GET",
  path: "/tickets/search",
  conn: %{assigns: %{current_scope: scope}},
  query: %{"filter" => %{}}
}

{422, _} = Api.handle(request)
{:error, _} = Tools.call_tool("search_tickets", %{}, scope)

cases = [
  {"route hit", fn -> Api.operation("GET", "/tickets/search") end},
  {"route miss", fn -> Api.operation("GET", "/missing") end},
  {"HTTP invalid search", fn -> Api.handle(request) end},
  {"MCP invalid search", fn -> Tools.call_tool("search_tickets", %{}, scope) end},
  {"MCP missing tool", fn -> Tools.call_tool("no_tool", %{}, scope) end},
  {"MCP list", fn -> Tools.tools(scope) end},
  {"manifest", fn -> Roost.manifest(Helpdesk.Support) end}
]

n = 2000

measure = fn fun ->
  :erlang.garbage_collect()
  {:reductions, r} = Process.info(self(), :reductions)
  {us, :ok} = :timer.tc(fn -> Enum.each(1..n, fn _ -> fun.() end) end)
  {:reductions, total} = Process.info(self(), :reductions)
  {Float.round(us / n, 2), round((total - r) / n)}
end

IO.puts("Helpdesk, median of 5 runs of #{n} calls. Time and reductions per call.")

for {label, fun} <- cases do
  for _ <- 1..400, do: fun.()
  samples = for _ <- 1..5, do: measure.(fun)
  {us, reds} = Enum.at(Enum.sort(samples), 2)
  IO.puts("#{label} | #{us} us | #{reds} reductions")
end
