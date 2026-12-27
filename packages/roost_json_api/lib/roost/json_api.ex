defmodule Roost.JsonApi do
  @moduledoc """
  An HTTP API over a domain. It lives outside the domain and reads entries of `Roost.Manifest`.
  Outputs, filters and sorts are allowlists. Nothing is served by default.

      defmodule HelpdeskWeb.Api do
        use Roost.JsonApi, domain: Helpdesk.Support, scope: fn conn -> conn.assigns.current_scope end

        index :list_tickets,
          fields: [:id, :subject, :status, :priority, :overdue?],
          filter: [:status, :priority, :overdue?],
          sort: [:priority, :subject],
          max_page_size: 100

        get :get_ticket, fields: [:id, :subject, :status]
        post :open_ticket, fields: [:id, :subject, :status]
        patch :close_ticket, route: "/:id/close", fields: [:id, :status, :closed_at]
        delete :remove_ticket

        route :get, "/reports/teams", :team_report
      end

  The word decides the route and the format. The words, the routes and both formats are AshJsonApi's.

  ## Rows, as JSON:API has them

  | Word | Takes | Default route | Answers |
  |---|---|---|---|
  | `index` | a list read | `GET /tickets` | 200, a list of resources |
  | `get` | a read with `by:` | `GET /tickets/:id` | 200, a resource |
  | `post` | a create | `POST /tickets` | 201 for a new resource, 200 if it may already exist |
  | `patch` | an update or a transition | `PATCH /tickets/:id` | 200, a resource |
  | `delete` | a delete | `DELETE /tickets/:id` | 200, a resource |

  They follow [JSON:API](https://jsonapi.org/format/): input is
  `{"data": {"type": "tickets", "attributes": {...}}}` and a resource has a `type`, an `id` and `attributes`.
  A `type` or an `id` that is sent has to be the right one, and may be left out. `post` also takes a custom
  operation that returns a row, and `patch` and `delete` one with `on:` that returns its schema.

  A read takes its declared arguments as `filter[text]=printer`, or `filter[ids][]=1` for an array.
  A named path segment can supply an argument instead. A field filter and an argument cannot
  share a name. The OpenAPI document gives the names, types and constraints.

  A list takes `filter[field]=value`, `filter[field][in][]=a&filter[field][in][]=b`, `sort=-field,other`,
  `page[limit]=n`, `page[after]=cursor` and `fields[type]=a,b`, and `links.next` is the next page or null.
  The cursor contains the sort values and the resource id. Include every sort field in `fields:`,
  even the ones in the read's `order_by:`. A sparse fieldset changes the attributes on the page only.
  There are no relationships in a resource, so `include` is refused.

  A read fetches the requested fields. A write returns its own result without a
  second query. Put derived response fields in the operation's `load:`, including
  on a `defoperation` that returns a resource.

  A row the caller cannot read has `"meta": {"visible": false}` in place of attributes, and a hard
  delete `"meta": {"deleted": true}`. With `returns: :outcome`, the document's top-level `meta.outcome`
  is `"written"` or `"kept"`, independent of whether the caller can see the row.

  ## Everything else, with `route`

  JSON:API says nothing of an operation that is not about one kind of row. `route method, path, operation`
  serves a custom operation in a plain format: input is `{"data": {...arguments}}`, or the query of a `GET`,
  and the answer is the value itself, as JSON. A `POST` answers 201 and any other method 200. An operation
  that returns `:ok` answers `{"success": true}`. Use `application/json` for these request
  and success bodies. Resource documents and all errors use `application/vnd.api+json`.
  Declare a JSON-compatible `returns:` type. For rows, return typed maps of the public fields
  or use a resource route for the schema.
  For a GET with an object argument, send its fields under the argument name,
  as in `?options[name]=Ada`. Prefer a request body for nested objects or arrays of objects.

  ## Paths

  A path is under the name of the schema's table. `base "/support", type: "ticket" do ... end` puts the
  routes in it under another path, and names the resources; `route:` replaces what follows it. A `:name` in
  a path is a scalar argument of the operation, except `:id` (or the field of `by:`), which names the row.
  A literal segment may use percent escapes. Each segment is decoded once, after splitting on slashes.
  Both the original and decoded segments must be valid UTF-8. Invalid literals fail to compile.
  An invalid request path gives a 400 even if no route matches.

  ## Several domains

  `domain:` says whose operations the API serves. A `base`, or a line of its own, can name another domain:

      base "/billing", domain: Shop.Billing do
        index :list_invoices, fields: [:id, :total]
        route :post, "/close_month", :close_month
      end

  There is one scope, one `errors:` and one OpenAPI document for all of them, so no two operations served may
  have the same name.

  ## Errors

  They are JSON:API error objects, with a `code` for programs: `invalid`, `not_found`, `not_allowed` or what
  the operation gave. `errors:`, a function, may replace one: it is given the reason, or an exception the
  operation raised, and the scope, and returns `%{status: 429, code: :rate_limited, detail: "...", meta: %{...}}`
  or nil to leave it. Use an integer HTTP error status from 400 to 599. With the scope it can
  answer 401 to a caller who is not signed in. Input the operation does
  not take is `{:invalid, [{name, text}]}`. An exception it does not answer is raised again.

  ## The module

  It is a Plug. `handle/1` takes `%{method:, path:, query:, body:, conn:}` and returns `{status, document}`;
  `base_path:` (a list of segments) prefixes the links it writes. `openapi/0` describes the routes as an
  OpenAPI 3.1 document. `operation(method, path)` names the operation a request is for, or nil. The scope
  function receives the conn (or the request map). Both `scope:` and `errors:` accept an anonymous
  function or a capture, including a private function in the API module.
  """
  alias Roost.JsonApi.BadRequest

  @methods [:get, :post, :put, :patch, :delete]

  defmacro __using__(opts) do
    opts = Keyword.validate!(opts, [:domain, :scope, :errors])

    quote do
      import Roost.JsonApi, only: :macros
      Module.register_attribute(__MODULE__, :roost_routes, accumulate: true)
      @roost_base nil
      @roost_api_domain unquote(opts[:domain])
      @before_compile Roost.JsonApi
      @after_verify Roost.JsonApi

      @doc false
      def __roost_api__(:domain), do: @roost_api_domain
      def __roost_api__(:errors), do: unquote(opts[:errors])
      @doc false
      def __roost_api__(:scope, conn), do: unquote(Keyword.fetch!(opts, :scope)).(conn)
    end
  end

  @doc "Puts the routes in the block under `path`, one in another adding to it. `type:` names their resources, and
  `domain:` whose operations they are."
  defmacro base(path, opts \\ [], block)
  defmacro base(path, opts, do: block), do: base_ast(path, opts, block)

  defp base_ast(path, opts, block) do
    quote do
      outer = @roost_base
      @roost_base Roost.JsonApi.__base__(outer, unquote(path), unquote(opts))
      unquote(block)
      @roost_base outer
    end
  end

  @doc false
  def __base__(outer, path, opts) do
    opts = Keyword.validate!(opts, [:type, :domain])
    outer = outer || %{path: [], type: nil, domain: nil}

    %{
      path: outer.path ++ segments!(path),
      type: opts[:type] || outer.type,
      domain: opts[:domain] || outer.domain
    }
  end

  @doc "A list read: `GET`, with `fields:`, `filter:`, `sort:` and `max_page_size:`."
  defmacro index(operation, opts \\ []), do: word(:index, operation, opts)
  @doc "A read by key: `GET`."
  defmacro get(operation, opts \\ []), do: word(:get, operation, opts)
  @doc "A create, or a custom operation that returns a new row: `POST`."
  defmacro post(operation, opts \\ []), do: word(:post, operation, opts)
  @doc "A write on a row: `PATCH`."
  defmacro patch(operation, opts \\ []), do: word(:patch, operation, opts)
  @doc "A delete: `DELETE`."
  defmacro delete(operation, opts \\ []), do: word(:delete, operation, opts)

  @doc "A custom operation at a method and path of your choice, in the plain format."
  defmacro route(method, path, operation, opts \\ []) do
    quote do
      @roost_routes {:route, unquote(operation), [method: unquote(method), route: unquote(path)] ++ unquote(opts),
                     @roost_base}
    end
  end

  defp word(word, operation, opts) do
    quote do
      @roost_routes {unquote(word), unquote(operation), unquote(opts), @roost_base}
    end
  end

  defmacro __before_compile__(env) do
    default = Module.get_attribute(env.module, :roost_api_domain)
    declared = env.module |> Module.get_attribute(:roost_routes) |> Enum.reverse()

    # Only the API's own words are static. The table and key can change with the domain.
    routes =
      for {word, name, opts, base} <- declared do
        %{
          word: word,
          method: method(word, opts),
          domain: opts[:domain] || (base && base.domain) || default,
          op: name,
          type: base && base.type,
          path: {base && base.path, if(opts[:route], do: segments!(opts[:route]))},
          opts: Keyword.drop(opts, [:route, :method, :domain])
        }
      end

    quote do
      def __roost_api__(:routes), do: unquote(Macro.escape(routes))

      @doc "Handles one request map; returns `{status, document}`."
      def handle(request), do: Roost.JsonApi.handle(__MODULE__, request)

      @doc "The routes as an OpenAPI 3.1 document."
      def openapi, do: Roost.JsonApi.OpenApi.document(__MODULE__)

      @doc "The name of the operation that answers `method` and `path`, or nil."
      def operation(method, path) do
        case Roost.JsonApi.match(__MODULE__, method, path) do
          {route, _params} -> route.op.name
          _ -> nil
        end
      end

      @behaviour Plug
      @impl Plug
      def init(opts), do: opts
      @impl Plug
      def call(conn, _opts), do: Roost.JsonApi.Plug.call(__MODULE__, conn)
    end
  end

  # --------------------------------------------------------------- declarations

  @doc false
  # Compile-time checks of what is served, run once the domain is compiled.
  def __after_verify__(api) do
    if domain = api.__roost_api__(:domain), do: domain!(api, domain, nil)
    routes = routes(api)
    Enum.each(routes, &check!/1)

    for {{method, path}, [_, _ | _] = same} <- Enum.group_by(routes, &{&1.method, shape(&1)}) do
      raise ArgumentError,
            "#{Enum.map_join(same, " and ", & &1.op.name)} share the route #{method} /#{Enum.join(path, "/")}; " <>
              "give one of them a route: of its own"
    end

    for {name, [_, _ | _]} <- Enum.group_by(routes, & &1.op.name),
        do: raise(ArgumentError, "#{name} is served twice; the operations of an API need names of their own")

    :ok
  end

  # Two paths are one when only the names of their parameters differ.
  defp shape(route), do: Enum.map(route.path, &if(is_atom(&1), do: :":", else: &1))

  @doc false
  def routes(api), do: routes(api, nil)

  defp routes(api, method) do
    for route <- api.__roost_api__(:routes), method == nil or method == route.method do
      domain!(api, route.domain, route.op)
      op = Roost.Manifest.operation!(route.domain, route.op)
      row = if route.word != :route, do: row(op)
      table = if schema = row || op.schema, do: schema.__schema__(:source)
      key = Roost.Surface.key(op)

      {prefix, tail} = route.path
      prefix = prefix || if(route.word != :route and table, do: [table], else: [])
      tail = tail || if(route.word in [:get, :patch, :delete], do: [key || :id], else: [])

      Map.merge(route, %{path: prefix ++ tail, key: key, type: route.type || table, op: op, row: row})
    end
  end

  defp domain!(api, nil, name), do: raise(ArgumentError, "#{inspect(api)}: #{name} needs a domain:")

  defp domain!(api, domain, _name) do
    unless Roost.Domain.domain?(domain),
      do: raise(ArgumentError, "#{inspect(api)}: domain: #{inspect(domain)} is not a Roost domain")
  end

  # The schema whose rows an operation answers with.
  defp row(%{kind: :action, returns: type}), do: if(is_atom(type) and Roost.Schema.schema?(type), do: type)
  defp row(%{custom: %{run: true}} = op), do: if(op.returns == op.schema, do: op.schema)
  defp row(op), do: op.schema

  defp method(:index, _), do: "GET"
  defp method(:route, opts), do: opts[:method] |> to_string() |> String.upcase()
  defp method(word, _), do: word |> Atom.to_string() |> String.upcase()

  @doc false
  # A path as strings, with each `:name` in it an atom.
  def segments!(path) do
    unless is_binary(path) and String.starts_with?(path, "/"),
      do: raise(ArgumentError, "a route starts with /, got: #{inspect(path)}")

    for segment <- String.split(path, "/", trim: true) do
      case segment do
        ":" <> name -> String.to_atom(name)
        text -> decode_segment(text) || raise(ArgumentError, "a route needs valid UTF-8 in each segment")
      end
    end
  end

  # The original spelling can appear in a 404, the decoded text in an argument.
  defp decode_segment(text) do
    decoded = URI.decode(text)
    if String.valid?(text) and String.valid?(decoded), do: decoded
  end

  defp check!(%{word: word, op: op, opts: opts} = route) do
    label = "#{word} #{op.name}"
    refuse = fn why -> raise ArgumentError, "#{label}: #{why}" end

    if op.target == :many, do: refuse.("a route names one row, and target: :many takes a list or a filter")
    fits!(route, refuse)

    known = %{index: [:fields, :filter, :sort, :max_page_size], route: []}
    unknown = Keyword.keys(opts) -- Map.get(known, word, [:fields])
    if unknown != [], do: refuse.("#{inspect(unknown)} are not options of #{word}")

    if route.row do
      keys = route.row.__schema__(:primary_key)
      if not match?([_], keys), do: refuse.("a JSON:API resource needs one primary key")
      # Every resource shows the key as "id", even with a sparse fieldset.
      opts = Keyword.update(opts, :fields, keys, &(keys ++ &1))
      Roost.Surface.check!(%{op | schema: route.row}, opts, label)
    end

    params = for name when is_atom(name) <- route.path, do: name
    if params != Enum.uniq(params), do: refuse.("its path names a parameter twice")
    if route.key && route.key not in params, do: refuse.("its path needs :#{route.key}, which names the row")
    inputs = Map.new(op.accept ++ op.args, &{&1.name, &1.type})

    for name <- params, name != route.key do
      unless Map.has_key?(inputs, name), do: refuse.("its path has :#{name}, and the operation takes no such argument")

      if Roost.Json.type(inputs[name])["type"] in ["array", "object"],
        do: refuse.("path argument :#{name} must be a scalar. Use the query or body for arrays and objects")
    end

    if Map.has_key?(inputs, route.key),
      do: refuse.(":#{route.key} names the row, and the operation takes an argument of that name")
  end

  defp fits!(%{word: :route, op: op} = route, refuse) do
    if String.downcase(route.method) not in Enum.map(@methods, &to_string/1),
      do: refuse.("takes a method, one of #{inspect(@methods)}")

    cond do
      not op.custom.run -> refuse.("serves custom operations; #{word_for(op)} serves this one")
      op.returns == :any -> refuse.("needs returns:, which says what it answers")
      row(op) != nil -> refuse.("it returns a row; serve it with #{word_for(op)}")
      op.returns == :ok -> :ok
      true -> Roost.Json.result(op.returns)
    end
  end

  defp fits!(%{word: word, op: op, row: row}, refuse) do
    if op.custom.run and op.returns == :any, do: refuse.("needs returns:, which says what it answers")
    if row == nil, do: refuse.("it returns no row of a schema; serve it with route")
    if word != word_for(op), do: refuse.("serve this operation with #{word_for(op)}")
  end

  defp word_for(%{kind: :read, by: nil}), do: :index
  defp word_for(%{kind: :read}), do: :get
  defp word_for(%{kind: kind}) when kind in [:create, :action], do: :post
  defp word_for(%{kind: :delete}), do: :delete
  defp word_for(_), do: :patch

  # -------------------------------------------------------------------- routing

  @doc false
  def handle(api, request), do: elem(response(api, request), 1)

  @doc false
  def media_type(:route), do: "application/json"
  def media_type(_), do: "application/vnd.api+json"

  @doc false
  # Without a tag a conflict may have kept the row. A replacement and
  # an insert both write, so only a write without replace: proves insertion.
  def success_status(%{method: "POST", op: %{conflict: []}}, _), do: 201
  def success_status(%{op: %{replace: []}}, :written), do: 201
  def success_status(_, _), do: 200

  @doc false
  def response(api, request) do
    path = segments(request[:path])
    method = request[:method] || "GET"

    case match(api, method, path) do
      :invalid_path ->
        {media_type(:error), error(400, :bad_request, "the path is not valid UTF-8")}

      nil ->
        detail = "no route for #{String.upcase(to_string(method))} /#{Enum.join(path, "/")}"
        {media_type(:error), error(404, :not_found, detail)}

      {route, params} ->
        check!(route)
        # The scope is the application's own code, so its errors are not the operation's.
        scope = api.__roost_api__(:scope, request[:conn] || request)
        {status, _} = reply = Roost.Scope.once(fn -> answer(api, route, scope, params, request) end)
        {media_type(if(status in 200..299, do: route.word, else: :error)), reply}
    end
  end

  defp answer(api, route, scope, params, request) do
    dispatch(route, scope, params, request)
  rescue
    e in BadRequest ->
      error(e.status, e.code, e.message)

    e ->
      case replaced(api, scope, e) do
        nil -> reraise e, __STACKTRACE__
        answered -> answered
      end
  else
    {:error, reason} -> replaced(api, scope, reason) || usual(route, reason)
    answered -> answered
  end

  @doc false
  def match(api, method, path) do
    path = Enum.map(segments(path), &decode_segment/1)
    if nil in path, do: :invalid_path, else: find_route(api, String.upcase(to_string(method)), path)
  end

  defp find_route(api, method, path) do
    # A path written out goes before one with a parameter in its place: /tickets/new is not a ticket.
    api
    |> routes(method)
    |> Enum.filter(&(length(&1.path) == length(path)))
    |> Enum.sort_by(fn route -> Enum.map(route.path, &if(is_atom(&1), do: 1, else: 0)) end)
    |> Enum.find_value(fn route ->
      if Enum.all?(Enum.zip(route.path, path), fn {want, is} -> is_atom(want) or want == is end),
        do: {route, for({name, value} when is_atom(name) <- Enum.zip(route.path, path), into: %{}, do: {name, value})}
    end)
  end

  defp segments(path) when is_list(path), do: path
  defp segments(path), do: path |> to_string() |> String.split("/", trim: true)

  defp dispatch(%{word: word} = route, scope, params, request) when word in [:index, :get] do
    query = query(request)
    fields = fields(route, query)
    {given, filter} = Map.split(group(query, "filter"), Roost.Surface.argument_names(route.op))
    opts = [where: filters(route, filter), load: Roost.Surface.loads(route, fields)]

    with {:ok, args} <- input(route, given, params) do
      if word == :index do
        index(route, scope, args, opts, fields, request, query)
      else
        with {:ok, row} <- Roost.Surface.read(route, scope, params[route.key], args, opts),
             do: {200, %{"data" => resource(route, row, fields)}}
      end
    end
  end

  defp dispatch(%{word: :route} = route, scope, params, request) do
    input = if route.method == "GET", do: query_input(route, request), else: request |> data() |> Kernel.||(%{})

    with {:ok, input} <- input(route, input, params),
         {:ok, value} <- run(route, scope, params, input) do
      value = if route.op.returns == :ok, do: %{"success" => true}, else: Roost.Json.encode(value)
      {success_status(route, nil), value}
    end
  end

  defp dispatch(route, scope, params, request) do
    fields = fields(route, query(request))

    with {:ok, input} <- input(route, attributes(route, params, request), params),
         {:ok, result} <- run(route, scope, params, input) do
      {tag, row} = if route.op.returns == :outcome, do: result, else: {nil, result}
      doc = %{"data" => resource(route, row, fields)}
      doc = if tag, do: Map.put(doc, "meta", %{"outcome" => Atom.to_string(tag)}), else: doc
      {success_status(route, tag), doc}
    end
  end

  defp index(route, scope, args, opts, fields, request, query) do
    page = group(query, "page")
    limit = page_limit(text(page, "limit", "page[limit]"), route.opts[:max_page_size] || 100)
    cursor = text(page, "after", "page[after]")
    sort = sort(route, text(query, "sort", "sort"))
    opts = opts ++ [order_by: sort, page: [limit: limit, after: cursor]]

    with {:ok, page} <- Roost.Surface.read(route, scope, nil, args, opts) do
      next = if page.after, do: next_link(route, request, query, limit, page.after)
      {200, %{"data" => Enum.map(page.entries, &resource(route, &1, fields)), "links" => %{"next" => next}}}
    end
  rescue
    e in ArgumentError ->
      if e.message == "invalid page cursor", do: bad!(e.message), else: reraise(e, __STACKTRACE__)
  end

  defp run(%{key: nil} = route, scope, _params, input), do: apply(route.domain, route.op.name, [scope, input])
  defp run(route, scope, params, input), do: apply(route.domain, route.op.name, [scope, params[route.key], input])

  # ---------------------------------------------------------------------- input

  # What the operation takes, with the parameters of the path. Anything else that is sent is refused by
  # name, or a misspelled attribute would be ignored without a word.
  defp input(route, given, params) do
    named = for {name, value} <- params, name != route.key, into: %{}, do: {Atom.to_string(name), value}

    known =
      for i <- route.op.accept ++ route.op.args, name = Atom.to_string(i.name), not is_map_key(named, name), do: name

    # A changeset function may cast anything.
    unknown = if route.op.custom.changeset, do: [], else: Map.keys(given) -- known

    if unknown == [],
      do: {:ok, Map.merge(given, named)},
      else: {:error, {:invalid, for(name <- Enum.sort(unknown), do: {name, "is not accepted here"})}}
  end

  defp query_input(route, request) do
    Map.take(query(request), Roost.Surface.argument_names(route.op))
  end

  defp attributes(route, params, request) do
    data = data(request) || %{}
    same!(data["type"], route.type, "type")
    if route.key == :id, do: same!(data["id"], params[:id], "id")

    case Map.get(data, "attributes", %{}) do
      %{} = attributes -> attributes
      _ -> bad!("attributes must be an object")
    end
  end

  defp same!(nil, _, _), do: :ok

  defp same!(given, is, what) do
    if to_string_or_nil(given) != to_string(is),
      do: raise(BadRequest, status: 409, code: :conflict, message: "data.#{what} is not the #{what} of this URL")
  end

  defp to_string_or_nil(v) when is_binary(v) or is_number(v), do: to_string(v)
  defp to_string_or_nil(_), do: nil

  defp data(request) do
    case request[:body] do
      %{"data" => %{} = data} -> data
      nil -> nil
      %{} = body when map_size(body) == 0 -> nil
      _ -> bad!("the body must be an object with an object under data")
    end
  end

  # Query parameters are the client's: `filter[a][b]=c` is a nested map and `sort[]=a` a list.
  defp query(request) do
    query = request[:query] || %{}
    if is_map_key(query, "include"), do: bad!("include is not supported")
    query
  end

  defp group(query, name) do
    case query[name] do
      nil -> %{}
      %{} = params -> params
      _ -> bad!("#{name} must be #{name}[...]=value")
    end
  end

  defp text(params, key, label) do
    case params[key] do
      nil -> nil
      v when is_binary(v) -> v
      v when is_number(v) or is_boolean(v) -> to_string(v)
      _ -> bad!("#{label} must be a single value")
    end
  end

  defp fields(route, query) do
    allowed = Keyword.get(route.opts, :fields, [:id])

    case query |> group("fields") |> text(route.type, "fields[#{route.type}]") do
      nil ->
        allowed

      list ->
        wanted = list |> String.split(",", trim: true)
        known = Map.new(allowed, &{Atom.to_string(&1), &1})
        unknown = Enum.reject(wanted, &Map.has_key?(known, &1))
        if unknown != [], do: bad!("no such fields: #{Enum.join(unknown, ", ")}")
        Enum.map(wanted, &known[&1])
    end
  end

  defp filters(route, filter) do
    allowed = Map.new(Keyword.get(route.opts, :filter, []), &{Atom.to_string(&1), &1})

    for {key, given} <- filter do
      field = Map.get(allowed, key) || bad!("filter on #{key} is not allowed")

      case given do
        %{"in" => list} = only when map_size(only) == 1 and is_list(list) ->
          {:op, :in, [{:ref, [], field}, {:lit, Enum.map(list, &value(route, field, key, &1))}]}

        %{"eq" => one} = only when map_size(only) == 1 ->
          {:op, :==, [{:ref, [], field}, {:lit, value(route, field, key, one)}]}

        one ->
          {:op, :==, [{:ref, [], field}, {:lit, value(route, field, key, one)}]}
      end
    end
  end

  defp value(route, field, key, given) do
    text = text(%{key => given}, key, "filter[#{key}]") || bad!("filter[#{key}] has no value")

    case Roost.Manifest.cast_filter(route.row, field, text) do
      {:ok, value} -> value
      _ -> bad!("invalid value for filter[#{key}]: #{inspect(text)}")
    end
  end

  defp sort(_route, nil), do: []

  defp sort(route, sort) do
    for key <- String.split(sort, ",", trim: true) do
      Roost.Surface.sort(route.opts[:sort] || [], key) || bad!("sort by #{key} is not allowed")
    end
  end

  defp page_limit(nil, max), do: max

  defp page_limit(raw, max) do
    case Integer.parse(raw) do
      {n, ""} when n > 0 and n <= max -> n
      _ -> bad!("page[limit] must be between 1 and #{max}")
    end
  end

  defp bad!(message), do: raise(BadRequest, message: message)

  # ------------------------------------------------------------------- output

  # The next page keeps the filters, the sort and the fields of this one. Other parameters were
  # not checked, so they are not repeated.
  defp next_link(route, request, query, limit, cursor) do
    query =
      query
      |> Map.take(["filter", "sort"])
      |> Map.put("fields", Map.take(group(query, "fields"), [route.type]))
      |> Map.put("page", %{"limit" => to_string(limit), "after" => cursor})

    path = (request[:base_path] || []) ++ segments(request.path)
    encoded = Enum.map_join(path, "/", fn part -> URI.encode(URI.decode(part), &URI.char_unreserved?/1) end)
    "/#{encoded}?" <> Plug.Conn.Query.encode(query)
  end

  defp resource(route, {:deleted, id}, _fields),
    do: %{"type" => route.type, "id" => to_string(id), "meta" => %{"deleted" => true}}

  # The row may have been written or kept. Neither makes its fields readable.
  defp resource(route, %Roost.NotVisible{id: id}, _fields) do
    doc = %{"type" => route.type, "meta" => %{"visible" => false}}
    if is_nil(id), do: doc, else: Map.put(doc, "id", to_string(id))
  end

  defp resource(route, row, fields) do
    [pk] = route.row.__schema__(:primary_key)

    %{
      "type" => route.type,
      "id" => to_string(Map.fetch!(row, pk)),
      "attributes" => for(f <- fields, f != pk, into: %{}, do: {Atom.to_string(f), Roost.Json.encode(Map.get(row, f))})
    }
  end

  # ------------------------------------------------------------------- errors

  defp replaced(api, scope, reason) do
    fun = api.__roost_api__(:errors)

    with true <- fun != nil, %{status: status, code: code} = error <- fun.(reason, scope) do
      unless status in 400..599,
        do: raise(ArgumentError, "errors: expected a status from 400 to 599, got #{inspect(status)}")

      {status,
       %{"errors" => [object(status, code, error[:detail] || to_string(code), Map.take(error, [:title, :meta]))]}}
    else
      _ -> nil
    end
  end

  defp usual(route, %Ecto.Changeset{} = cs) do
    errors = for {field, detail} <- Roost.Json.errors(cs), do: object(422, :invalid, detail, source(route, field))
    {422, %{"errors" => errors}}
  end

  defp usual(route, {:invalid, [{_, _} | _] = fields}),
    do: {422, %{"errors" => for({name, text} <- fields, do: object(422, :invalid, text, source(route, name)))}}

  defp usual(_, :not_found), do: error(404, :not_found, "not found")
  defp usual(_, reason) when reason in [:not_allowed, :forbidden], do: error(403, reason, "not allowed")
  defp usual(_, :conflict), do: error(409, :conflict, "conflict")
  defp usual(_, reason) when is_atom(reason) or is_binary(reason), do: error(422, reason, to_string(reason))
  # Any other term is internal to the application, so it is not shown.
  defp usual(_, _reason), do: error(422, :failed, "the operation failed")

  # Where the value came from: the path or the query, or a place in the body.
  defp source(route, field) do
    name = to_string(field)

    cond do
      Enum.any?(route.path, &(is_atom(&1) and to_string(&1) == name)) ->
        %{source: %{"parameter" => name}}

      route.op.kind == :read ->
        %{source: %{"parameter" => "filter[#{name}]"}}

      route.method == "GET" ->
        %{source: %{"parameter" => name}}

      route.word == :route ->
        %{source: %{"pointer" => "/data/#{name}"}}

      true ->
        %{source: %{"pointer" => "/data/attributes/#{name}"}}
    end
  end

  @doc false
  def error(status, code, detail), do: {status, %{"errors" => [object(status, code, detail)]}}

  defp object(status, code, detail, more \\ %{}) do
    more = for {key, value} <- more, value != nil, into: %{}, do: {to_string(key), Roost.Json.encode(value)}
    Map.merge(%{"status" => to_string(status), "code" => to_string(code), "detail" => detail}, more)
  end
end

defmodule Roost.JsonApi.BadRequest do
  @moduledoc false
  defexception [:message, status: 400, code: :bad_request]
end
