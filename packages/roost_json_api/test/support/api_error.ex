defmodule Roost.JsonApiTest.Refused do
  @moduledoc "The message an API that must be refused is refused with."
  def api(domain, body) do
    Roost.Test.CompileError.message(
      "use Roost.JsonApi, domain: #{inspect(domain)}, scope: &Function.identity/1\n" <> body
    )
  end
end
