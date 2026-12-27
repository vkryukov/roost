defmodule Roost.Domain do
  @moduledoc """
  A domain is your Repo with a scope: named operations, each a function that takes the scope
  first and returns ordinary Ecto values.

      defmodule Helpdesk.Support do
        use Roost.Domain, repo: Helpdesk.Repo, notify: [Helpdesk.Broadcasts]

        read :list_tickets, Ticket
        read :get_ticket, Ticket, by: :id
        create :open_ticket, Ticket, accept: [:subject, :priority]
        transition :close_ticket, Ticket, :status, from: :open, to: :closed
        update :bump_ticket, Ticket, where: priority != :urgent, set: [priority: ...]
        delete :remove_ticket, Ticket, set: [deleted_at: now()]
      end

  With `notify:`, Roost delivers events after commit. If the application also
  starts transactions directly on its Repo, put `use Roost.Transaction` there.
  Roost warns and drops events inside transactions whose commit it cannot observe.

  `where:`, `ensure:`, `order_by:` entries, `set:` values and `to:` are expressions written bare, as in a
  rule, and are checked against the schema at compile time. `where:` may be a list; it means the
  `and` of its elements. A `set:` value, and `to:`, is an expression only when its syntax is one (a name, a
  dotted path, an operator, `if`/`cond` or a function `Roost.Expr` documents). Roost checks
  literals such as `-1` and `:open` against the column type. Splice Elixir inside an expression with `^`.

  ## Operations and the functions they define

    * `read name, Schema` - `name(scope, opts_or_query \\\\ [])` returns a list, or a
      `Roost.Page` with `page:`. Options: `where:`, `order_by:`, `load:`, `limit:`, `offset:`,
      `page: [limit:, after:]` (in place of `limit:` and `offset:`), or a `Roost.Query`. The operation's own `where:`, `order_by:`,
      `load:` and `limit:` are defaults (a preparation): wheres are ANDed, loads added, the
      caller's order and limit win.
    * `read name, Schema, by: :field` - `name(scope, value, opts \\\\ [])` returns `{:ok, row}` or
      `{:error, :not_found}`. The caller may add `where:` and `load:`. A key that does not cast to the field's type, or is or casts to
      `nil`, is `{:error, :not_found}`.
    * A read with `args:` takes its input just before the options, after the key if it has one.
      A successful list, page or projection comes back as `{:ok, result}`. A lookup still answers
      `{:ok, row}` or `{:error, :not_found}`. Invalid input gives `{:error, changeset}` in both cases.
    * `create name, Schema, accept: [...]` - `name(scope, params)`. Roost builds the changeset
      from `accept:` and the field constraints; `changeset: &fun/2` replaces it and `validate:
      &fun/1` adds to it. The tenant is stamped from the scope; the rule named after the
      operation is checked against the new row. `{:ok, row}`, `{:error, %Ecto.Changeset{}}` or
      `{:error, :not_allowed}`. `set:` gives the new row what the caller has no say in; see "What a create sets" below.
      `conflict:` and `replace:` say what a row that is there already means;
      see "Insert or update" below.
    * `update name, Schema, where:, set:, ensure:` - `name(scope, target, params \\\\ %{})`, one
      guarded UPDATE. `accept:` adds fields cast from `params`; `args:` declares arguments
      (`arg.x` in expressions). A write whose body does the work is
      `defoperation ..., on: Schema` below.
    * `transition name, Schema, :field, from:, to:, set:` - an update with
      `where: field in from` and `set: [field: to]`; `Roost.manifest/1` lists them.
    * `delete name, Schema` - a guarded DELETE; with `set:` a soft delete (an UPDATE).
    * `defoperation name(scope, args), allow: ... do ... end` - a custom operation:
      `name(scope, args \\\\ %{})` runs the body in the domain's transaction, or without one with
      `transaction: false`. See `defoperation/3`.
    * `defoperation name(scope, target, args), on: Schema, allow: ... do ... end` - a custom
      write: `name(scope, target, params \\\\ %{})`. See `defoperation/3`.

  ## Options

  What each takes. An option that is not in its column, has the wrong shape or would do nothing is a
  compile error, and so is an option given twice. Roost checks `set:`, `from:` and `to:` against their
  columns, binding caller facts when needed. Use `accept:` or `changeset:` for Ecto input casting.
  An order-sensitive sum or average can appear in a list read. Adding `page:` requires a repeatable
  filter and order, including the defaults.

  #{Roost.Options.markdown()}

  Beyond the table:

    * `description:` says what the operation is for. It becomes the function's documentation and is what an
      API document or an agent's tool list shows. An argument and a schema's `field` take one too
    * a `create` needs `accept:` or `changeset:`, not both; `accept: []` takes no input
    * an `update` needs `set:`, `accept:` or `changeset:`. Each input name belongs to either `accept:` or `args:`
    * `accept:` and `set:` name columns that may be written: not the tenant, in an update not the
      primary key, and no embed in `accept:`
    * `new.field` is read only by `replace:` and `where:` of a create, and names a field it accepts or sets
    * every argument needs a use in an expression or a custom body. On writes to existing rows with
      only `args:`, `validate:` may also use them
    * `validate:` needs `accept:`, `changeset:` or `args:` beside it, except in a `create`
    * `errors:` does not go with `target: :many`, where a miss is always `:not_found`

  ## Asking a question with inputs

      read :search_tickets, Ticket,
        args: [text: [type: :string, required: true, max_length: 80]],
        where: contains(lower(subject), lower(arg.text))

      Support.search_tickets(scope, text: "printer")
      Support.search_tickets(scope, %{"text" => "printer"}, only: :count)
      Support.changeset(:search_tickets, scope, params)

  Use a map for form input or a keyword list of argument names. Pass `%{}` to use all defaults.
  The declared `where:` sees the cast values. It sees the same masked columns and related rows as a
  caller's filter. A filter passed in the call narrows the result further and has no access to `arg.`.

  ## Abilities

  A write is checked against the rule for its ability: the operation's name, or the atom given
  as `ability:` on `create`, `update`, `delete`, `transition` and `defoperation ..., on:`.
  Several operations may share an ability, so one permit covers them:

      update :bump_ticket, Ticket, ability: :raise_priority, where: priority != :urgent, set: [...]
      # in Ticket: permit :raise_priority, mine?

  A read is checked against `:read`, unless it names an ability too. That is for rows with a second audience:
  an address is read by its owner, and somebody else may only find out that they can write to it.

      read :list_addresses, Address
      read :reachable, Address, ability: :start_thread
      # in Address: permit :read, account_id == actor.account_id
      #             permit :start_thread, is_nil(archived_at) and (public or exists(contacts, id == actor.id))

  Such a read answers the rows its own rule allows, whether or not `:read` does, with every column that no
  `hide` masks: hide what the second audience must not see, or answer with chosen fields, as a `returns:`, a
  route and a tool do. Everything else about it is the same. The rows a filter, a derive or a load
  follows from there pass their own `:read`. Only the declaration names the ability; a caller cannot. Say what to
  load in the read itself: `load/3` reads a row again under `:read`.

  `:read` and `:all` are reserved, including when a write takes its ability from its name.
  `can?/3`, `load: [can: [...]]`, events and
  errors stay keyed by the operation's name. A rule that names an operation whose ability is
  another fails compilation. `mix roost.rules --check` reports rule names no operation has.

  ## What a create sets

      create :post_comment, Comment,
        accept: [:ticket_id, :body],
        set: [author_id: actor.id, state: :visible, posted_at: now()]

  The values are constants, or read the caller, `arg.` and `now()`. There is no row yet, so they read no field.
  Take an owner from the caller like this in place of accepting it and refusing the wrong one in a rule. What a caller sends for
  such a field is ignored, as anything outside of `accept:` is.

  As in an update, `set:` comes after `validate:`. That function and the changeset of a form hold the
  input alone. A `changeset:` or `validate:` that writes the same field raises. A field that nothing gives has its default.

  ## Insert or update

      create :save_setting, Setting,
        accept: [:user_id, :name, :value],
        conflict: [:user_id, :name],
        replace: [:value]

  `conflict:` names a `unique` of the schema, without the tenant, or its primary key. When a row has those
  values already, the operation answers that row in place of an error. With `replace:` the row first takes
  those fields from the new one, and its `updated_at`; a field the caller left out is replaced by its
  default. Without `replace:` the row stays as it is and no event is sent. The database decides the
  conflict in the insert itself. When that writes nothing, Roost reads the row under the same rule.

      create :import_ticket, Ticket,
        accept: [:subject],
        args: [source_id: [type: :uuid, required: true]],
        set: [id: arg.source_id],
        conflict: [:id],
        returns: :outcome

  With `returns: :outcome` the answer is `{:ok, {:written, row}}` or `{:ok, {:kept, row}}`.
  Here `:written` means the import was new. Only a write sends an event, with
  `{:written, row}` as its result. A row in either answer has the usual masks or is a
  `Roost.NotVisible`. Offer this choice only to callers who may learn of an existing
  row. Even without a tag, a returned id or a refusal can reveal a conflict.

  An entry of `replace:` may also be `field: expression`, which reads the row that is there, and the new one
  as `new.field`. `where:` reads both too, and says when the row is replaced at all:

      create :count_use, Use, accept: [:user_id, :day, :n], conflict: [:user_id, :day], replace: [n: n + new.n]

      create :record_best, Score,
        accept: [:user_id, :points],
        conflict: [:user_id],
        replace: [:points],
        where: points < new.points,
        returns: :outcome

  Here `:written` means a personal best, whether it was the first score or beat
  the previous one. A tie gives `:kept`. A create needs `conflict:` to offer this
  choice and, with `replace:`, a `where:` that can leave a previous row alone.

  When `where:` does not hold, the answer is the row as it is, as without `replace:`. A limit that must
  refuse belongs in `ensure:`, such as `ensure: n <= arg.cap`: it looks at the row as it becomes, a new one
  too, and a failure undoes the write.

  The rule has to allow the row that is there, both as it is and as it becomes, or the answer is
  `{:error, :not_allowed}`. That is also the answer for a row of another tenant, which only a value unique
  across tenants can meet. A nil in `conflict:` meets no row, unless the index is `NULLS NOT DISTINCT`.

  ## Targets and results

  An update, a transition or a delete takes one row by default (`target: :one`): a struct or an
  id, and it returns that row. Passing a list or a filter raises `ArgumentError`. Declare
  `target: :many` for a list of structs or ids (all or nothing, returning the rows in input
  order), `where: expr` or a `Roost.Query` (returning the count); `target: :any` accepts both.

  A written row the caller can no longer read comes back as `%Roost.NotVisible{id: id}` in the
  row's place, from creates as from updates. A hard delete returns `{:deleted, id}`.

  A write on a row that is there needs a schema with one primary key. A create takes a key of several columns
  too, and then `Roost.NotVisible` and an event name the row by a map of them.

  A create, update, transition or soft delete can load the same fields as a read.
  The result and the event's `result` include them. A filter still answers with a count.

      @card [:overdue?, :assignee_label]
      read :ticket_card, Ticket, by: :id, load: @card
      create :open_ticket, Ticket, accept: [:subject, :priority], load: @card

  This uses the scoped read of the written rows inside the transaction. If the
  write could have answered from `RETURNING` alone, asking for loads adds that read.
  Put derived fields needed by a route or tool in that list. Neither adapter
  issues another query to build the response.

  A `defoperation` can declare the same `load:` when it returns a row or a
  list of rows. Return the write's answer directly. If assigning a case moves
  it out of the caller's view, a new lookup could fail and undo the assignment.
  Loading passes a visibility marker or deletion acknowledgement through.

  ## Errors

  Invalid input is an `Ecto.Changeset`. A miss on a list is `:not_found`. For a single target,
  `errors: :readable` (the default) answers `:not_found` when the actor cannot read the row and
  `:not_allowed` when they can; `errors: :opaque` always answers `:not_found`; `errors: :detailed`
  tells `:forbidden` (the rule) from `:conflict` (the precondition), for conditions that are
  public anyway. A failed `ensure:` is `:ensure_failed`.

  A relationship load accepts a child `Roost.Query` with filters, order and further
  loads. The child inherits the scope and runs under its own read rules.

  ## An answer that is not rows

  A read takes `only:` in the call, for when the rows themselves are not wanted:

      Support.list_tickets(scope, only: :count)                 # 12
      Support.list_tickets(scope, where: expr(overdue?), only: :any?)   # true
      Support.list_tickets(scope, only: :id)                    # [7, 9]
      Support.list_tickets(scope, only: [:id, :overdue?])       # [%{id: 7, overdue?: true}, ...]
      Support.get_ticket(scope, id, only: :subject)             # {:ok, "Printer on fire"}

  The same rule, `where:`, `limit:` and `offset:` apply. A count or existence test skips the
  default order and refuses an explicit sort. A hidden value is nil. Fields are columns and
  SQL derives. Default loads are skipped. To select a column named `count` or `query`, use a
  list such as `only: [:count]`.

  ## A named read in Ecto

      with {:ok, query} <- Support.search_tickets(scope, params, only: :query) do
        totals = from(t in query, group_by: t.status, select: {t.status, count(t.id)})
        {:ok, Map.new(Repo.all(totals))}
      end

  A list read with `only: :query` returns a sealed `Ecto.Query`, as `Roost.query/3` does.
  It keeps the tenant, ability, masks and filters inside the subquery. `limit:` and `offset:`
  choose the subset inside it. Order the final result in Ecto. Bind the caller's scope afresh
  on each request. An explicit `load:` can add SQL derives as columns in this mode alone
  among the `only:` answers. A page or a lock needs an executed read.

  ## Rows that nobody else may change

  `lock: true` in the call of a read locks the rows it gives until the transaction ends, on PostgreSQL:

      transact(fn ->
        with {:ok, account} <- get_account(scope, id, lock: true), do: settle(scope, account)
      end)

  Another caller that wants to lock or change them waits. `lock: :skip_locked` passes over rows that somebody has locked, for
  workers that take the next job. What the read loads is left out. Outside of a transaction it raises,
  and on SQLite, which locks no rows. A guarded write needs none of this: its check and its change are one statement.

  ## Also defined

  `changeset(operation, scope, params \\\\ %{})` for forms, `load(scope, records, loads)`,
  `can?(scope, operation, record)` for a write on an existing row, `transact(fun, opts)`,
  `repo()`.

  Whether a caller can read a row is `match?({:ok, _}, get_ticket(scope, id, only: :id))`. `can?/3` does not reserve the row, nor
  predict a body, a constraint or `ensure:`. A write whose `where:` reads arguments has no such check: run it and handle the answer.

  Changes to associations give a field error. Write related rows through their own
  operations. Insert data is checked too. Deferred insert callbacks run only at
  execution and their changes are checked before persistence.

  Arguments and changesets are cast and validated before the transaction starts, so a caller inside
  `transact/1` can handle invalid input and go on. With only `args:` on a guarded write,
  `validate:` receives the changeset of the arguments, and the operation gets what it leaves
  in them. A create always validates the new row, even with `accept: []`.

  With both fields and arguments, the form and an invalid submission show errors for both.
  The changeset keeps its schema and only field changes. Phoenix gets the arguments from
  `params`, including defaults. A `changeset:` or `validate:` callback works on the fields and
  can run even when an argument is invalid. With just arguments, give the form a name with
  `to_form(changeset, as: :search)`. A database uniqueness error returns the submitted form
  with an error on the constrained field. The callback runs only once.

  A declared argument read by an expression must also fit its portable type. Invalid
  values give a field error before the write, including a computed transition destination
  such as `to: arg.next`. Arguments used only by Elixir keep Ecto's casting rules.

  A blank (`""`, or only whitespace except in a `:binary`) for an accepted field is no value. A create uses the field's
  default, as if it had been left out. An update clears the field: it becomes `nil`, or its default where
  that is empty (`""`, `[]` or `%{}`), and is refused when the field is `required: true`. A field that has a default and may
  not be empty should say `required: true`, or clearing it reaches the database, which raises on a
  `NOT NULL` column. A `changeset:` function casts as Ecto does, with the default in both.

  An update, a transition and a soft delete renew `updated_at`, as Ecto's `Repo.update` does, unless they
  write it themselves. One that writes nothing leaves it.

  An update does not read its row first. In the changeset its `changeset:` or `validate:` function
  receives, a field that was not given is `%Roost.NotLoaded{}`; whatever the function casts or puts is
  written, a `nil` too. So read a field with `get_change/3` or `fetch_change/2`, not `get_field/3`, and
  give `unsafe_validate_unique/3` only fields that were all given. A custom type's `equal?/2` needs a
  clause for any other value. Use a `defoperation` for embeds. A guarded update returns a field error for
  a changed embed or input submitted to `cast_embed`, including an explicit clear. A callback that makes
  no change to an empty embed leaves no change for Roost to see.
  A form preview runs the same validation. It shows schema defaults in place of the markers.
  """

  defmacro __using__(opts) do
    opts = Keyword.validate!(opts, [:repo, notify: []])

    quote do
      import Roost.Domain, only: :macros
      import Roost.Expr, only: [expr: 1]
      @roost_repo unquote(Keyword.fetch!(opts, :repo))
      @roost_notify unquote(Keyword.get(opts, :notify, []))

      Module.register_attribute(__MODULE__, :roost_operations, accumulate: true)
      @before_compile Roost.Domain
      @after_verify Roost.Domain

      @doc "The Repo this domain runs on."
      def repo, do: @roost_repo

      @doc "Like `c:Ecto.Repo.transact/2` for a function or an `Ecto.Multi`. Deliver events after the outer commit."
      def transact(fun_or_multi, opts \\ []), do: Roost.Transaction.transact(@roost_repo, fun_or_multi, opts)

      @doc "The changeset an operation would build, for a form."
      def changeset(operation, scope, params \\ %{}),
        do: Roost.Changeset.preview(__roost__(:operation, operation), scope, params)

      @doc "Loads derived fields, relationships or `can` onto records. Leaves write acknowledgements in place."
      def load(scope, records, loads), do: Roost.Domain.__load__(__MODULE__, scope, records, loads)

      @doc "Whether the scope may run `operation`, a write, on `record` now: its rule and precondition."
      def can?(scope, operation, record), do: Roost.Domain.__can__(__MODULE__, scope, operation, record)
    end
  end

  @doc """
  A named operation with a private function body. `allow:` says who may call it: `true` for every
  caller, or a condition on the caller, such as `actor.role == :admin`. It is decided before the
  arguments are cast, with no SQL, so it reads facts of the scope only. Any other check belongs in the body.

      defoperation count_days(_scope, args), allow: actor.operator?, args: [day: :date], returns: :integer do
        {:ok, Reports.count(args.day)}
      end

      defoperation purge(scope, _args), allow: actor.role in [:admin, :operator], returns: :ok do
        if scope.plan == :pro, do: Purge.run(), else: {:error, :not_allowed}
      end

  `returns:` takes non-parameterized types such as `:date`, `:decimal` or `{:array, :uuid}`,
  plus the result-only forms listed in `Roost.Operation`. Results are checked, never cast.
  The body runs in the domain's transaction: `{:error, _}`, or a result that does not match
  `returns:`, rolls back everything it wrote.

  With `returns: Ticket` or `returns: {:array, Ticket}`, `load: [:overdue?]`
  loads the result under the caller's scope after the body succeeds and before
  the event. The declared load refreshes even a value the body already read.
  To keep a calculation specific to the call, return it in a typed map.
  The returned schema needs one primary key and may differ from
  the target. As with `load/3`, rows the scoped read cannot find stay as supplied.
  The body is responsible for returning only rows the caller may see.

  ### Without the transaction

  Some work has to commit in steps: call another service between two writes, retry, or tell others only after
  the commit. `transaction: false` runs the body as it is, and the body opens the transactions it needs:

      defoperation import_file(scope, args), allow: actor.operator?, transaction: false, args: [path: :string] do
        with {:ok, rows} <- Files.read(args.path),
             {:ok, count} <- transact(fn -> store(scope, rows) end),
             do: {:ok, count}
      end

  Everything else holds: the gate, the arguments, the checked result, the tools and routes. What changes is that an
  `{:error, _}`, or a result that does not match `returns:`, undoes nothing the body has committed. The event is
  delivered when the body returns, or with the transaction the caller has open. Work that only server code
  calls needs no operation: write a function.

  ### A body elsewhere

  A body that lives in another module is a one-line call:

      defoperation team_report(scope, _args), allow: true do
        {:ok, Helpdesk.Reports.by_team(scope)}
      end

  ## A custom write on a schema

  With `on: Schema` and a head of `(scope, target, args)`, the operation is a write whose body
  does the work: `name(scope, target, params \\\\ %{})`. The body receives a `Roost.Target`
  carrying the scope, the schema, the ability (the operation's name unless `ability:` names
  another) and the caller's target.

      defoperation escalate_ticket(scope, tickets, args),
        on: Ticket,
        allow: true,
        where: priority != :urgent,
        args: [reason: [type: :string, required: true, min_length: 10]],
        returns: Ticket do
        with {:ok, ticket} <- Roost.update(tickets, set: [priority: :urgent]),
             {:ok, _} <- Repo.insert(%AuditEntry{ticket_id: ticket.id, event: args.reason}),
             do: {:ok, ticket}
      end

  On a target, `set:` can clear a nullable map, array or decimal column with literal `nil`.
  To write a value to one of these columns, declare an `update` with `accept:` or `changeset:`.
  That update has its own policy, preconditions and events. Calling it from a body does
  not apply the target's guard to it.

  The options are `allow:` (required), `ability:`, `target:`, `errors:`, `args:`, `returns:`,
  `load:`, `where:` and `kind:` (`:update`, the default, or `:delete`: the kind in the manifest
  and in events). With `returns: Schema` the body may also return
  `%Roost.NotVisible{}` and, for `kind: :delete`, `{:deleted, id}`.

  `Roost.delete(target)` applies the declared precondition as it stands.
  `Roost.update/2` and `Roost.delete/2` on the target
  compile it with any `where:` the body passes as one conjunction in the guarded statement. `arg.`
  in the declared one reads the operation's declared arguments; in the body's it also reads the
  `args:` the body passes (a key that redefines a declared argument raises). A miss is reported per
  `errors:`.
  `can?/3` and `load: [can: [...]]` are the gate (decided in Elixir, no SQL), the rule and the
  declared `where:`; a `where:` that reads `arg.` cannot be asked about.

  The boundary: the body is trusted code. The rule and the declared `where:` gate only writes
  made through the target. They promise nothing about what else the body does, about locks it
  takes, or about a body that never uses the target.
  """
  defmacro defoperation(head, opts, do: body), do: custom(head, opts, body, __CALLER__)

  @doc "`defoperation/3` with its body as `do:` among the options, as `def` takes it."
  defmacro defoperation(head, opts) do
    case Keyword.pop(opts, :do, :none) do
      {:none, _} -> raise ArgumentError, "defoperation #{Macro.to_string(head)} needs a body: do ... end"
      {body, opts} -> custom(head, opts, body, __CALLER__)
    end
  end

  @doc "A list, or one row with `by:`. Use `args:` for typed inputs to the declared `where:`."
  defmacro read(name, schema, opts \\ []), do: op(:read, name, schema, opts, __CALLER__)
  @doc "A create from `accept:`ed fields."
  defmacro create(name, schema, opts), do: op(:create, name, schema, opts, __CALLER__)
  @doc "A guarded update."
  defmacro update(name, schema, opts), do: op(:update, name, schema, opts, __CALLER__)
  @doc "A guarded delete; with `set:` a soft delete."
  defmacro delete(name, schema, opts \\ []), do: op(:delete, name, schema, opts, __CALLER__)

  @doc """
  A state change: sugar for `where: field in from` and `set: [field: to]`.

  `from:` is a state or a list of them, never `nil`.
  """
  defmacro transition(name, schema, field, opts),
    do: op(:transition, name, schema, opts, __CALLER__, field: field)

  defp custom({name, _, params}, opts, body, env) when is_atom(name) and length(params) in [2, 3] do
    on? = Keyword.has_key?(opts, :on)

    if on? and length(params) != 3, do: raise(ArgumentError, "#{name}: on: needs a head of (scope, target, args)")

    if not on? and length(params) != 2,
      do: raise(ArgumentError, "#{name}: a head of (scope, target, args) needs on: Schema")

    unless Keyword.has_key?(opts, :allow),
      do: raise(ArgumentError, "#{name}: defoperation needs allow: (allow: true admits every caller)")

    kind = if on?, do: :custom_write, else: :custom
    run = :"__roost_body_#{name}__"

    quote do
      unquote(op(kind, name, nil, opts, env, run: run))
      defp unquote(run)(unquote_splicing(params)), do: unquote(body)
    end
  end

  defp custom(head, _opts, _body, _env) do
    raise ArgumentError,
          "defoperation #{Macro.to_string(head)}: the head is name(scope, args), or name(scope, target, args) with on: Schema"
  end

  defp op(kind, name, schema, opts, env, extra \\ []) do
    # Check names before evaluating values, or a typo can look like an unknown variable.
    if Keyword.keyword?(opts) do
      label = "#{kind} #{if is_atom(name), do: name, else: Macro.to_string(name)}"
      Roost.Options.names!(Roost.Options.form(kind, opts), label, opts)
    end

    quote do
      @roost_operations {unquote(env.line),
                         Roost.Operation.new(
                           unquote(kind),
                           unquote(name),
                           unquote(schema),
                           unquote(declared_opts(opts, env)),
                           unquote(extra)
                         )}
    end
  end

  # Rewrites the bare expressions of a declaration. A list in where: is rewritten element by
  # element; order_by: entries that are field names stay atoms.
  defp declared_opts(opts, env) when is_list(opts) do
    Enum.map(opts, fn
      {:allow, true} -> {:allow, true}
      {:where, list} when is_list(list) -> {:where, Enum.map(list, &Roost.Expr.declared(&1, env))}
      {key, e} when key in [:where, :ensure, :allow] -> {key, Roost.Expr.declared(e, env)}
      {key, set} when key in [:set, :replace] and is_list(set) -> {key, Enum.map(set, &declared_set(&1, env))}
      {:to, state} -> {:to, Roost.Expr.declared_value(state, env)}
      {:order_by, order} when is_list(order) -> {:order_by, Enum.map(order, &declared_order(&1, env))}
      other -> other
    end)
  end

  defp declared_opts(opts, _env), do: opts

  defp declared_set({field, value}, env) when is_atom(field), do: {field, Roost.Expr.declared_value(value, env)}
  defp declared_set(other, _env), do: other

  defp declared_order({dir, e}, env) when is_atom(dir) and not is_atom(e), do: {dir, Roost.Expr.declared(e, env)}
  defp declared_order(other, _env), do: other

  @doc "True when `module` is a Roost domain."
  def domain?(module), do: Code.ensure_loaded?(module) and function_exported?(module, :__roost__, 2)

  defmacro __before_compile__(env) do
    declarations = env.module |> Module.get_attribute(:roost_operations) |> Enum.reverse()
    names = for {_, op} <- declarations, do: op.name
    dupes = names -- Enum.uniq(names)
    if dupes != [], do: raise(ArgumentError, "#{inspect(env.module)} declares #{inspect(Enum.uniq(dupes))} twice")

    ops = Map.new(declarations, fn {_, op} -> {op.name, op} end)
    functions = for {line, op} <- declarations, do: function(env.module, op, line)

    quote do
      @doc false
      def __roost__(:operations), do: Enum.map(unquote(names), &__roost__(:operation, &1))
      def __roost__(:repo), do: @roost_repo
      def __roost__(:notify), do: @roost_notify

      @doc false
      def __roost__(:operation, name) do
        Roost.Operation.fetch!(unquote(Macro.escape(ops)), __MODULE__, name)
      end

      unquote_splicing(functions)
    end
  end

  # The public head lives on the declaration's own line. No earlier function
  # clause may intercept a call to the operation that a surface will publish.
  defp function(module, op, line) do
    name = op.name
    {args, call} = signature(op)
    arity = length(args)
    kind = if op.run, do: :defoperation, else: op.kind

    for n <- (arity - 1)..arity, name == :__roost__ or Module.defines?(module, {name, n}) do
      raise ArgumentError, "#{name}: #{kind} conflicts with an existing function #{name}/#{n}"
    end

    quote line: line do
      @doc unquote(op.description)
      def unquote(name)(unquote_splicing(args)), do: unquote(call)
    end
  end

  defp signature(%{kind: :read} = op) do
    key = if op.by, do: quote(do: key)
    params = if op.args != [], do: quote(do: params)
    inputs = List.wrap(key) ++ List.wrap(params)
    args = quote(do: [scope, unquote_splicing(inputs), opts \\ []])
    call = quote(do: Roost.Domain.__read__(__MODULE__, unquote(op.name), scope, unquote(key), unquote(params), opts))
    {args, call}
  end

  defp signature(%{kind: kind, name: name, run: run}) do
    {args, target, arity} =
      if kind in [:create, :action],
        do: {quote(do: [scope, params \\ %{}]), nil, 2},
        else: {quote(do: [scope, target, params \\ %{}]), quote(do: target), 3}

    body = if run, do: quote(do: &(unquote(Macro.var(run, nil)) / unquote(arity)))
    {args, quote(do: Roost.Domain.__run__(__MODULE__, unquote(name), scope, unquote(target), params, unquote(body)))}
  end

  # ------------------------------------------------------------------ runtime

  @doc false
  def __read__(domain, name, scope, key, params, query) do
    op = domain.__roost__(:operation, name)
    # A keyword in this position is input. Reject stray read options instead
    # of dropping a caller's filter when all arguments happen to be optional.
    if is_list(params), do: Keyword.validate!(params, Keyword.keys(op.args))

    with {:ok, args} <- Roost.Args.cast(op.args, params, op.expression_args) do
      Roost.Scope.once(scope, fn scope ->
        opts = read_opts(domain, op, scope, args, query)

        result =
          cond do
            op.by -> Roost.get_by(domain.repo(), scope, op.schema, op.by, key, opts, op.ability)
            opts[:page] -> Roost.page(domain.repo(), scope, op.schema, opts, op.ability)
            true -> Roost.all(domain.repo(), scope, op.schema, opts, op.ability)
          end

        if op.args != [] and is_nil(op.by), do: {:ok, result}, else: result
      end)
    end
  end

  defp read_opts(domain, op, scope, args, %Roost.Query{} = query) do
    if query.schema != op.schema,
      do: raise(ArgumentError, "#{op.name} reads #{inspect(op.schema)}, the query is over #{inspect(query.schema)}")

    read_opts(domain, op, scope, args, Roost.Query.to_opts(query))
  end

  defp read_opts(domain, op, scope, args, given) when is_list(given) do
    opts = Roost.Options.read_defaults(given, op)
    declared = if op.args == [], do: List.wrap(op.where), else: [{op, args}]
    # Default loads belong to whole rows. Pass explicit requests through
    # for the kernel to check against the effective options.
    load =
      if opts[:only] || opts[:lock],
        do: opts[:load],
        else: resolve_loads(domain, scope, op.schema, List.wrap(op.load) ++ List.wrap(opts[:load]))

    Keyword.merge(opts, where: declared ++ List.wrap(opts[:where]), load: load)
  end

  # can: [:close_ticket] is the operation's rule and its declared precondition.
  defp resolve_loads(domain, scope, schema, loads) do
    Enum.map(loads, fn
      {:can, names} ->
        {:can, Enum.map(List.wrap(names), &can_spec(domain, scope, schema, &1))}

      {name, %Roost.Query{} = query} ->
        related = Roost.Schema.loaded!(schema, name)
        {name, %{query | load: resolve_loads(domain, scope, related, List.wrap(query.load))}}

      {name, nested} when is_list(nested) ->
        if schema.__schema__(:association, name),
          do: {name, resolve_loads(domain, scope, Roost.Schema.loaded!(schema, name), nested)},
          else: {name, nested}

      other ->
        other
    end)
  end

  # An operation's gate is decided here, in Elixir, without SQL: a caller it denies gets false.
  # The answer is keyed by the operation's name and checked against its ability's rule.
  defp can_spec(domain, scope, schema, name) do
    op = Roost.Verify.can_op!(domain, schema, name)

    if Roost.Operation.allowed?(op, scope),
      do: {name, op.ability, op.where},
      else: {name, op.ability, {:lit, false}}
  end

  @doc false
  def __run__(domain, name, scope, target, params, body) do
    Roost.Scope.once(scope, fn scope ->
      op = domain.__roost__(:operation, name)
      check_target!(op, target)

      if Roost.Operation.allowed?(op, scope) do
        run(domain, op, scope, target, params, body)
      else
        {:error, :not_allowed}
      end
    end)
  end

  # Invalid input is answered before the transaction, so the caller can handle it and go on.
  defp run(domain, op, scope, target, params, body) when is_function(body) do
    with {:ok, args} <- Roost.Args.cast(op.args, params, op.expression_args) do
      run = fn owner ->
        {outcome, written} =
          if op.kind == :action do
            {body.(scope, args), []}
          else
            t = target(domain, op, scope, target, args)
            Roost.Transaction.collect(domain, fn -> body.(scope, t, args) end)
          end

        finish_body(domain, op, scope, written, outcome, owner)
      end

      if op.transaction?, do: Roost.Transaction.operation(domain.repo(), op.name, run), else: run.(nil)
    end
  end

  defp run(domain, op, scope, target, params, nil) do
    Roost.Changeset.submit(op, scope, params, fn cs, args ->
      if op.kind == :create do
        create(domain, op, scope, stamped(cs, op, scope, args), args)
      else
        accepted = if cs, do: Map.to_list(cs.changes), else: []

        Roost.Transaction.operation(domain.repo(), op.name, fn owner ->
          answer = write(domain, op, scope, target, args, accepted)
          finish_write(domain, op, scope, answer, owner)
        end)
      end
    end)
  end

  # What set: gives the new row. It reads no row, so its values are known here.
  defp stamped(cs, op, scope, args) do
    twice = for {f, _} <- op.set, is_map_key(cs.changes, f), do: f
    if twice != [], do: raise(ArgumentError, "#{op.name}: set: gives #{inspect(twice)} more than one value")

    for {f, e} <- op.set, reduce: cs do
      cs ->
        opts = [specs: op.args, args: args, scope: scope, row: false]
        %{expr: {:lit, v}} = Roost.Check.run(op.schema, e, {:set, f}, "#{op.name}: set: #{f}", opts)
        Ecto.Changeset.force_change(cs, f, v)
    end
  end

  # A filter answers with a count. Only resolve can: gates if we read rows.
  defp readback(_domain, %{load: load}, _scope) when load in [nil, []], do: nil

  defp readback(domain, op, scope),
    do: fn -> resolve_loads(domain, scope, op.schema, List.wrap(op.load)) end

  defp create(domain, op, scope, cs, args) do
    repo = domain.repo()
    facts = Roost.facts(scope, op.schema, op.ability)
    opts = op |> Map.take([:ensure, :conflict, :replace, :where]) |> Map.to_list()
    opts = opts ++ [args: args, specs: op.args, facts: facts, readback: readback(domain, op, scope)]
    insert = fn -> Roost.write_insert(repo, scope, op.schema, op.ability, cs, opts) end

    if Roost.alone?(repo, cs, op, facts) do
      with {:ok, result} <- Roost.alone(insert), do: finish_write(domain, op, scope, result, nil)
    else
      Roost.Transaction.operation(repo, op.name, fn owner -> finish_write(domain, op, scope, insert.(), owner) end)
    end
  end

  defp finish_write(domain, op, scope, {row, written}, owner) do
    # An insert and a replacement both return one row. A stale statement
    # that led to a lookup wrote nothing and sends no event.
    result =
      case {op.returns, written} do
        {:outcome, []} -> {:kept, row}
        {:outcome, [_]} -> {:written, row}
        _ -> row
      end

    if written != [], do: announce(domain, op, scope, written, result, owner)
    {:ok, result}
  end

  defp write(domain, op, scope, target, args, accepted) do
    repo = domain.repo()

    opts = [
      where: op.where,
      set: op.set,
      accepted: accepted,
      readback: readback(domain, op, scope),
      ensure: op.ensure,
      args: args,
      specs: op.args,
      errors: op.errors
    ]

    if op.kind == :delete and not op.soft?,
      do: Roost.write_delete(repo, scope, op.schema, op.ability, target, opts),
      else: Roost.write_update(repo, scope, op.schema, op.ability, target, opts)
  end

  defp target(domain, op, scope, target, args) do
    %Roost.Target{
      repo: domain.repo(),
      scope: scope,
      schema: op.schema,
      ability: op.ability,
      target: target,
      where: op.where,
      args: args,
      specs: op.args,
      domain: domain,
      operation: op.name,
      errors: op.errors
    }
  end

  defp finish_body(domain, op, scope, written, outcome, owner) do
    case outcome do
      {:ok, result} ->
        Roost.Operation.check!(op, result)

        result =
          if op.load in [nil, []] do
            result
          else
            if owner, do: Roost.Transaction.check!(owner, op.name)
            __load__(domain, scope, result, op.load)
          end

        announce(domain, op, scope, last_versions(op, written), result, owner)
        {:ok, result}

      {:error, reason} ->
        {:error, reason}

      other ->
        raise ArgumentError,
              "#{op.name}: the body must return {:ok, value} or {:error, reason}, got: #{inspect(other)}"
    end
  end

  # Rows were collected newest first. Only the last version goes in the event.
  defp last_versions(_op, []), do: []

  defp last_versions(op, written) do
    [pk] = op.schema.__schema__(:primary_key)
    written |> Enum.uniq_by(&Map.fetch!(&1, pk)) |> Enum.reverse()
  end

  defp check_target!(%{target: :one, name: name}, target) when is_list(target) do
    raise ArgumentError,
          "#{name} takes one row (target: :one); declare target: :many or :any for a list or a filter, got: #{inspect(target)}"
  end

  defp check_target!(%{target: :one, name: name}, %Roost.Query{}),
    do: raise(ArgumentError, "#{name} takes one row (target: :one); declare target: :many or :any for a query")

  defp check_target!(%{target: :many, name: name}, target)
       when not is_list(target) and not is_struct(target, Roost.Query) do
    raise ArgumentError, "#{name} takes a list or a filter (target: :many), got: #{inspect(target)}"
  end

  defp check_target!(_op, _target), do: :ok

  defp announce(domain, op, scope, written, result, owner) do
    if domain.__roost__(:notify) != [], do: Roost.Transaction.announce(event(domain, op, scope, written, result), owner)
  end

  defp event(domain, op, scope, written, result) do
    schema = op.schema
    ids = if written != [], do: Enum.map(written, &Roost.Schema.id(schema, &1)), else: result_ids(schema, result)

    %Roost.Event{
      domain: domain,
      operation: op.name,
      kind: op.kind,
      schema: schema,
      tenant: Roost.Scope.peek(scope, :tenant),
      actor: Roost.Scope.peek(scope, :actor),
      ids: ids,
      rows: written,
      result: result
    }
  end

  # A custom write that did not go through its target names its rows only by what it returns.
  defp result_ids(nil, _result), do: []
  defp result_ids(schema, list) when is_list(list), do: Enum.flat_map(list, &result_ids(schema, &1))
  defp result_ids(schema, %{__struct__: schema} = row), do: [Roost.Schema.id(schema, row)]
  defp result_ids(_schema, %Roost.NotVisible{id: id}) when id != nil, do: [id]
  defp result_ids(_schema, {:deleted, id}), do: [id]
  defp result_ids(_schema, _result), do: []

  defguardp is_marker(value)
            when is_struct(value, Roost.NotVisible) or
                   (is_tuple(value) and tuple_size(value) == 2 and elem(value, 0) == :deleted)

  @doc false
  def __load__(_domain, _scope, marker, _loads) when is_marker(marker), do: marker

  def __load__(domain, scope, records, loads) when is_list(records) do
    Roost.Scope.once(scope, fn scope ->
      case Enum.reject(records, &is_marker(&1)) do
        [] ->
          records

        [%{__struct__: schema} | _] = rows ->
          loads = resolve_loads(domain, scope, schema, List.wrap(loads))
          put_back(records, Roost.load(domain.repo(), scope, schema, rows, loads))
      end
    end)
  end

  def __load__(domain, scope, %{__struct__: _} = record, loads),
    do: domain |> __load__(scope, [record], loads) |> hd()

  defp put_back([marker | rest], rows) when is_marker(marker), do: [marker | put_back(rest, rows)]
  defp put_back([_ | rest], [row | rows]), do: [row | put_back(rest, rows)]
  defp put_back([], []), do: []

  @doc false
  def __can__(domain, scope, name, record) do
    Roost.Scope.once(scope, fn scope ->
      op = domain.__roost__(:operation, name)

      case can_spec(domain, scope, op.schema, name) do
        {^name, _, {:lit, false}} -> false
        {^name, ability, where} -> Roost.can?(domain.repo(), scope, op.schema, ability, record, where)
      end
    end)
  end

  @doc false
  def __after_verify__(domain), do: Roost.Verify.domain!(domain)
end
