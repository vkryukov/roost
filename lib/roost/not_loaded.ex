defmodule Roost.NotLoaded do
  @moduledoc """
  The value of a derived field, or of `can`, that a read did not ask for.

  It keeps "not loaded" apart from a loaded `nil`, as `Ecto.Association.NotLoaded` does for
  associations.
  """
  defstruct [:field]

  @type t :: %__MODULE__{field: atom}

  defimpl Inspect do
    def inspect(%{field: field}, _opts), do: "#Roost.NotLoaded<#{field}>"
  end
end
