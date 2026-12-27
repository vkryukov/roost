defmodule Roost.Test.Model.Checks do
  @moduledoc """
  The functions the operations below name in `validate:` and `changeset:`, each beside what it means
  for plain values, which is what the model uses.
  """
  import Ecto.Changeset

  @doc "`validate:`. Refuses the string `ab` and writes any other in capitals."
  def tidy(cs) do
    cs
    |> validate_change(:s, fn :s, s -> if s == "ab", do: [s: "is taken"], else: [] end)
    |> update_change(:s, &(&1 && String.upcase(&1)))
  end

  @doc "`changeset:`. Takes `n` and `s` without their constraints, and sets `b`."
  def by_hand(data, params), do: data |> cast(params, [:n, :s]) |> put_change(:b, true)

  @doc "The same for a create with `conflict:`, which needs the field that names the row."
  def by_code(data, params), do: data |> cast(params, [:n, :s, :code]) |> put_change(:b, true)

  def by_hand_fields(fun), do: if(fun == (&__MODULE__.by_code/2), do: [:n, :s, :code], else: [:n, :s])

  @doc "The same, but it would let the caller choose the tenant. A create must not."
  def abroad(data, params), do: data |> cast(params, [:n, :s, :tenant_id]) |> put_change(:b, true)

  @doc "What `tidy/1` makes of the values given: `{refused fields, values}`."
  def tidied(%{s: "ab"} = values), do: {[:s], values}
  def tidied(%{s: s} = values) when is_binary(s), do: {[], %{values | s: String.upcase(s)}}
  def tidied(values), do: {[], values}
end

# One domain per test repo, declaring the combinations of options a write can have. The coverage
# test in test/property_test.exs names any two options that no operation here has together, or that
# never appear one without the other.
for {repo, name} <- [{Roost.Test.SqliteRepo, Sqlite}, {Roost.Test.PgRepo, Postgres}] do
  defmodule Module.concat(Roost.Test.Model.Reads, name) do
    use Roost.Domain, repo: repo
    alias Roost.Test.Model.Item

    read :get, Item, by: :id, where: not (secret == 1) and (late? or parent.title != s)
    update :edit, Item, where: secret != 2 or not parent.group.quiet?, set: [note: "x"]
    # Rows the rule of :edit allows, whether or not :read does.
    read :editable, Item, ability: :edit
    read :get_editable, Item, by: :id, ability: :edit, where: not (secret == 1) and (late? or parent.title != s)
    @inputs [floor: [type: :integer, default: 0], omit: :integer, ids: {:array, :integer}]
    @filter expr(n >= arg.floor and not (secret == arg.omit) and (is_nil(arg.ids) or id in arg.ids))
    read :matching, Item, ability: :edit, args: @inputs, where: @filter, order_by: [:id]
    read :match, Item, by: :id, ability: :edit, args: @inputs, where: @filter
  end

  defmodule Module.concat(Roost.Test.Model.Ops, name) do
    use Roost.Domain, repo: repo, notify: [Roost.Test.Desk.Events]
    alias Roost.Test.Model.{Checks, Group, Item, Parent}

    create :make, Item, load: [:family], accept: [:n, :s, :b, :parent_id]
    create :make_tidy, Item, accept: [:s, :at, :st], validate: &Checks.tidy/1
    create :make_sound, Item, accept: [:n, :st, :parent_id], ensure: not parent.closed?
    create :make_shared, Item, accept: [:b, :n, :note], ability: :edit

    create :make_all, Item,
      accept: [:n, :s, :b, :parent_id],
      validate: &Checks.tidy/1,
      ensure: n != 2 or b,
      ability: :edit

    create :make_by_hand, Item, changeset: &Checks.by_hand/2

    create :make_by_hand_all, Item,
      changeset: &Checks.by_hand/2,
      validate: &Checks.tidy/1,
      ensure: n != 2,
      ability: :edit

    create :make_abroad, Item, changeset: &Checks.abroad/2

    # A row with the same code is kept, or takes the fields of replace:.
    create :keep, Item, accept: [:code, :n, :b], conflict: [:code]

    create :keep_tidy, Item,
      load: [:weight, :rate],
      accept: [:code, :s],
      returns: :outcome,
      validate: &Checks.tidy/1,
      conflict: [:code],
      ensure: n != 2,
      ability: :edit

    create :keep_hand, Item, changeset: &Checks.by_code/2, conflict: [:code], returns: :outcome
    create :put_in, Item, accept: [:code, :n, :s, :b, :parent_id], conflict: [:code], replace: [:n, :parent_id, :b]

    create :put_tidy, Item,
      accept: [:code, :s, :note],
      validate: &Checks.tidy/1,
      conflict: [:code],
      replace: [:s, :note]

    create :put_sound, Item,
      accept: [:code, :n, :st],
      conflict: [:code],
      replace: [:st, :n],
      ensure: n != 2 or b,
      ability: :edit

    create :put_hand, Item, changeset: &Checks.by_code/2, conflict: [:code], replace: [:n, :b]

    # Expressions over both rows, and a condition on them.
    create :tally, Item, accept: [:code, :n, :x], conflict: [:code], replace: [n: n + new.n, note: "seen", x: new.x / n]

    create :put_when, Item,
      accept: [:code, :n, :s, :b],
      conflict: [:code],
      replace: [:s, b: not new.b, n: if(new.n > n, do: new.n, else: n)],
      where: s != new.s or parent.score == new.n

    create :put_less, Item, accept: [:code, :n], conflict: [:code], replace: [:n], where: new.n < n, returns: :outcome

    create :put_args, Item,
      load: [:weight, :family],
      accept: [:code, :n, :s],
      args: [k: [type: :integer, default: 1]],
      validate: &Checks.tidy/1,
      conflict: [:code],
      replace: [n: coalesce(new.n, 0) + arg.k, s: s <> new.s],
      where: n != arg.k,
      returns: :outcome,
      ensure: n != 2 or b,
      ability: :edit

    create :put_hand_args, Item,
      args: [k: :integer],
      changeset: &Checks.by_code/2,
      conflict: [:code],
      replace: [secret: arg.k, st: :live],
      where: is_nil(arg.k) or n < new.n

    create :keep_args, Item,
      accept: [:code, :n],
      args: [k: :integer],
      conflict: [:code],
      ensure: n != arg.k,
      returns: :outcome

    create :make_args, Item, accept: [:n, :b], args: [k: [type: :integer, required: true]], ensure: n < arg.k

    # What a create sets: constants, and values of the caller, the arguments and the clock.
    create :make_set, Item, accept: [:n], set: [b: true, st: :live, note: "made", parent_id: actor.parent_id]
    create :make_set_only, Item, accept: [], set: [n: 2, x: 1, s: nil, at: now(), at_us: ago(actor.level, :hour)]

    # The validator sees no change to s. The name belongs to the argument.
    create :make_arg_only, Item,
      accept: [],
      args: [s: :string],
      set: [note: arg.s],
      validate: &Checks.tidy/1,
      ability: :edit

    create :make_set_args, Item,
      accept: [:s],
      args: [k: [type: :integer, default: 3], w: :string],
      validate: &Checks.tidy/1,
      set: [n: if(actor.admin, do: arg.k, else: coalesce(actor.level, 1) + 1), secret: arg.k, note: arg.w]

    create :make_set_hand, Item,
      load: [:family],
      changeset: &Checks.by_hand/2,
      set: [parent_id: actor.parent_id, x: 0.5],
      ensure: n != 2,
      ability: :edit

    create :keep_set, Item,
      accept: [:n],
      args: [c: :integer],
      set: [code: arg.c, b: true],
      conflict: [:code],
      returns: :outcome

    create :put_set, Item,
      accept: [:code, :n],
      set: [b: true, secret: actor.level, touched: ago(1, :day)],
      conflict: [:code],
      replace: [:b, :secret, n: n + new.secret],
      where: n != new.n,
      ability: :edit

    # Only the rule for :all names these, so who is asking decides them.
    create :make_admin, Item, load: [:weight], accept: [:n, :s]
    create :put_admin, Item, accept: [:code, :n], conflict: [:code], replace: [n: n + new.n]
    update :edit_admin, Item, accept: [:s]
    create :add_group, Group, accept: [:name, :level, :open]
    update :change_group, Group, accept: [:name, :level]

    # Many rows at once, held to a condition some of them fail, often with nothing to set.
    update :annotate, Item, accept: [:note], ensure: n > 0, target: :many, ability: :edit

    update :annotate_but, Item,
      args: [k: :integer],
      set: [note: "seen"],
      ensure: n != arg.k,
      target: :any,
      ability: :edit

    update :bump, Item, where: n < 3 and not late?, set: [n: n + 1, note: s]
    update :swap, Item, set: [n: secret, secret: n, at: touched, naive: local], target: :many
    update :stamp, Item, set: [at: now(), b: not kept?], errors: :opaque
    update :sink, Item, set: [st: :gone, s: coalesce(s, "x") <> "b"], ensure: n > 0
    update :retouch, Item, set: [touched: at]
    update :edit_text, Item, accept: [:s, :n, :st]
    update :edit_hand, Item, load: [:kept?], changeset: &Checks.by_hand/2, errors: :detailed
    update :edit_tidy, Item, accept: [:s, :note], validate: &Checks.tidy/1
    update :edit_sound, Item, accept: [:n, :parent_id], ensure: not parent.closed? and n != 2
    update :edit_any, Item, accept: [:b, :at], target: :any
    update :edit_told, Item, accept: [:b, :st], errors: :detailed
    update :edit_shared, Item, accept: [:n, :s], ability: :edit
    update :edit_where, Item, accept: [:s], where: n >= arg.k, args: [k: [type: :integer, default: 1, max: 5]]

    update :put, Item,
      args: [s: [type: :string, max_length: 3], k: :integer],
      validate: &Checks.tidy/1,
      set: [s: arg.s, secret: arg.k]

    update :edit_all, Item,
      load: [:family, :rate],
      where: b or n != arg.k,
      args: [k: [type: :integer, required: true]],
      accept: [:s, :b],
      validate: &Checks.tidy/1,
      set: [n: n + arg.k, x: x + 1],
      ensure: n < 5 or n == arg.k,
      target: :any,
      errors: :detailed,
      ability: :edit

    update :hand_all, Item,
      where: kept? and n != arg.k,
      args: [k: [type: :integer, default: 2]],
      changeset: &Checks.by_hand/2,
      validate: &Checks.tidy/1,
      set: [x: n / arg.k, secret: arg.k],
      ensure: not late?,
      target: :many,
      ability: :edit

    transition :advance, Item, :n,
      load: [:weight],
      from: [0, 1],
      to: arg.k,
      args: [k: [type: :integer, required: true]],
      ability: :edit

    transition :finish, Item, :st, from: [:new, :live], to: :gone
    transition :revive, Item, :st, from: :gone, to: :live, where: n > 0, set: [at: ago(n, :hour)], errors: :detailed

    update :rename_parent, Parent, load: [:weights, :secrets], accept: [:name, :open]
    update :shut_parents, Parent, set: [open: false], where: not busy?, target: :any, errors: :detailed

    delete :drop, Item
    delete :drop_many, Item, target: :many
    delete :drop_old, Item, where: late?, errors: :detailed
    delete :drop_told, Item, errors: :opaque
    delete :drop_shared, Item, ability: :edit
    delete :drop_arg, Item, where: n == arg.k, args: [k: [type: :integer, default: 1]]
    delete :drop_tidy, Item, args: [s: :string], validate: &Checks.tidy/1

    delete :drop_all, Item,
      where: n == arg.k or s == arg.s,
      args: [k: :integer, s: :string],
      validate: &Checks.tidy/1,
      target: :any,
      errors: :detailed,
      ability: :edit

    delete :hide, Item, load: [:kept?], set: [st: :gone]
    delete :hide_sound, Item, set: [st: :gone], ensure: n != 2
    delete :hide_edit, Item, set: [st: :gone], accept: [:note]
    delete :hide_tidy, Item, set: [st: :gone], accept: [:note, :s], validate: &Checks.tidy/1
    delete :hide_hand, Item, set: [st: :gone], changeset: &Checks.by_hand/2
    delete :hide_arg, Item, set: [st: :gone, secret: arg.k], args: [k: [type: :integer, default: 3]]
    delete :hide_where, Item, set: [st: :gone], where: n > 0 or b
    delete :hide_told, Item, set: [st: :gone], accept: [:b], errors: :detailed
    delete :hide_many, Item, set: [st: :gone], target: :many
    delete :hide_shared, Item, set: [st: :gone], ability: :edit

    delete :hide_all, Item,
      load: [:weight],
      where: kept? or n == arg.k,
      args: [k: :integer],
      set: [st: :gone, note: "hidden"],
      accept: [:s],
      validate: &Checks.tidy/1,
      ensure: n != 1 or s != "A",
      target: :many,
      ability: :edit

    delete :hide_hand_all, Item,
      load: [:family, :rate],
      where: kept? or n == arg.k,
      args: [k: :integer],
      set: [st: :gone, secret: arg.k],
      changeset: &Checks.by_hand/2,
      validate: &Checks.tidy/1,
      ensure: n != 1,
      target: :any,
      errors: :opaque,
      ability: :edit
  end
end
