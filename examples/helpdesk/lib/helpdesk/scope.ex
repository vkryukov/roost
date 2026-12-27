defmodule Helpdesk.Scope do
  @moduledoc """
  The value every context function takes first, as Phoenix 1.8's generators write it.
  The actor and tenant are required. The `:now` field lets every use of `now()` and
  `ago/2` in a call share an instant, which tests can set explicitly.
  """
  use Roost.Scope, required: [:tenant, actor: [:id, :role]]

  defstruct [:actor, :tenant, :now]

  @type t :: %__MODULE__{}

  @doc "A scope for an actor (`%{id:, role:, team:}`) in a tenant."
  def new(actor, tenant), do: %__MODULE__{actor: Map.put_new(actor, :team, nil), tenant: tenant}
end
