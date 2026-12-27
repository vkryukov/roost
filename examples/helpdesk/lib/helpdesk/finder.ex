defmodule Helpdesk.Finder do
  @moduledoc "The one function an assistant in the helpdesk can call."
  use Roost.Mcp, domain: Helpdesk.Support

  tool :search_tickets, fields: [:id, :subject, :status], max_page_size: 5

  def functions(scope) do
    for tool <- tools(scope) do
      %{name: tool["name"], description: tool["description"], parameters: tool["inputSchema"]}
    end
  end
end
