# The reusable piece: "one step up in priority".
defmodule Helpdesk.Support.Priority do
  import Roost.Expr

  # An expression is data. This function is the whole "change".
  def one_step_up do
    expr(
      cond do
        priority == :low -> :normal
        priority == :normal -> :high
        true -> :urgent
      end
    )
  end
end
