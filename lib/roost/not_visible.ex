defmodule Roost.NotVisible do
  @moduledoc """
  A write that happened, in the place of a row the caller can no longer read.

  A write returns the row as the caller's read rule and masks show it. When the written row
  falls outside that rule (an update moved it out, a create made a row the creator may not
  read, a soft delete hid it), the result is `{:ok, %Roost.NotVisible{id: id}}`, or the marker
  in that row's place in a list result.

  `id` is the key the caller supplied, or the new row's key for a create: a map, when
  the key has several columns.

  The marker says nothing about the transaction. Outside a transaction the write has
  committed. Inside one the caller opened, it commits or rolls back with that transaction, as
  the caller decides. Never retry the write on seeing the marker.

  The marker sits inside `{:ok, _}` so that one spelling serves a single row and an element of
  a list. Match the struct to tell the two apart:

      case Support.close_ticket(scope, id) do
        {:ok, %Ticket{} = ticket} -> show(ticket)
        {:ok, %Roost.NotVisible{}} -> done()
        {:error, reason} -> fail(reason)
      end

  A bare `{:ok, ticket}` match also matches the marker, and fails on first field access with a
  `KeyError` naming `Roost.NotVisible`.
  """
  defstruct [:id]

  @type t :: %__MODULE__{id: term}
end
