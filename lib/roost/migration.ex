defmodule Roost.Migration do
  @moduledoc """
  What has to change in a database for it to hold what the schemas declare.

      $ mix roost.gen.migration add_priority

  The schemas say more than the names of columns: `required: true` is `null: false`, a `belongs_to` is a
  foreign key with an index, `unique` is a unique index, and the tenant column is never null and comes
  first in an index. This compares them with the tables as they are and writes the difference as an
  ordinary Ecto migration, to be read, edited and run like any other. There is no snapshot of the schemas
  to keep: the database is asked, so it has to be migrated first.

  **It only adds.** A table or column that no schema has is reported, never dropped, and may belong to
  somebody else. It cannot see a rename, which looks like one column that is missing and one too many;
  write that one by hand. A `NOT NULL` on a column that no schema requires is reported too.

  Columns of strings are `:text`, and a string, an integer or a time of any width counts as the same type.
  On SQLite, which cannot alter a column, a change of `null:` or type is reported instead of written, and
  types are not compared. A schema with a `@schema_prefix` is left out.

  `plan/2` compares and `source/2` writes the module.
  """

  @doc """
  Compares `schemas` with the database of `repo`. Returns `%{changes: changes, notes: notes}`: the changes
  a migration makes, in order, and lines of text about what it does not do.
  """
  def plan(repo, schemas) do
    schemas = Enum.filter(schemas, &(&1.__schema__(:source) != nil and &1.__schema__(:prefix) == nil))
    wanted = schemas |> Enum.group_by(& &1.__schema__(:source)) |> Map.new(fn {t, all} -> {t, table(all)} end)
    sqlite? = repo.__adapter__() == Ecto.Adapters.SQLite3
    found = actual(repo, Map.keys(wanted), sqlite?)
    {new, old} = wanted |> Map.keys() |> Enum.sort() |> Enum.split_with(&(found[&1] == nil))
    ordered = order(new, wanted, [])

    created =
      for {t, i} <- Enum.with_index(ordered) do
        # A table in a circle of references is created before the one it names, which SQLite allows.
        after_it = if sqlite?, do: [], else: Enum.drop(ordered, i + 1)
        {now, later} = Enum.split_with(wanted[t].columns, &(&1.ref == nil or &1.ref.table not in after_it))
        {{:create, t, now ++ Enum.map(later, &%{&1 | ref: nil})}, for(c <- later, do: {:refer, t, c})}
      end

    altered = Enum.map(old, &alter(&1, wanted[&1], found[&1], sqlite?))

    indexed =
      for t <- ordered ++ old, index <- wanted[t].indexes, not indexed?(index, (found[t] || %{indexes: []}).indexes) do
        {:index, t, index}
      end

    %{
      changes:
        Enum.map(created, &elem(&1, 0)) ++
          Enum.flat_map(created, &elem(&1, 1)) ++ Enum.flat_map(altered, &elem(&1, 0)) ++ indexed,
      notes: Enum.flat_map(altered, &elem(&1, 1))
    }
  end

  # --------------------------------------------------------- what schemas declare

  # Several schemas may read one table, each its own columns.
  defp table(schemas) do
    columns = schemas |> Enum.flat_map(&columns/1) |> Enum.group_by(& &1.name)

    names = schemas |> Enum.flat_map(&columns/1) |> Enum.map(& &1.name) |> Enum.uniq()

    merged =
      for name <- names, [first | _] = all <- [columns[name]] do
        %{first | null: Enum.all?(all, & &1.null), ref: Enum.find_value(all, & &1.ref)}
      end

    declared =
      for s <- schemas, i <- Roost.Schema.indexes(s), uniq: true, do: Map.take(i, [:columns, :unique, :where, :name])

    # A foreign key is looked up from the other side, within the tenant.
    references =
      for s <- schemas, c <- columns(s), c.ref != nil, not c.pk, uniq: true do
        columns = Enum.uniq(for(t <- List.wrap(s.__roost__(:tenant)), do: s.__schema__(:field_source, t)) ++ [c.name])
        name = Enum.join([s.__schema__(:source) | columns] ++ ["index"], "_")
        %{columns: columns, unique: false, where: nil, name: name}
      end

    references = Enum.reject(references, fn r -> Enum.any?(declared, &covers?(&1, r)) end)
    %{columns: merged, indexes: declared ++ references}
  end

  defp columns(schema) do
    keys = schema.__schema__(:primary_key)
    required = for {f, c} <- schema.__roost__(:constraints), c[:required], do: f
    never_nil = keys ++ schema.__schema__(:autogenerate_fields) ++ List.wrap(schema.__roost__(:tenant)) ++ required
    defaults = struct(schema)

    refs =
      for name <- schema.__schema__(:associations),
          %Ecto.Association.BelongsTo{queryable: related} = a when is_atom(related) <- [
            schema.__schema__(:association, name)
          ],
          into: %{} do
        column = related.__schema__(:field_source, a.related_key)
        {a.owner_key, %{table: related.__schema__(:source), column: column}}
      end

    for f <- schema.__schema__(:fields) do
      %{
        name: schema.__schema__(:field_source, f),
        type: type(schema.__schema__(:type, f)),
        null: f not in never_nil,
        pk: f in keys,
        serial: schema.__schema__(:autogenerate_id) |> serial?(f),
        ref: refs[f],
        default: default(Map.get(defaults, f))
      }
    end
  end

  # Ecto leaves a key of type :id to the database.
  defp serial?({_, f, :id}, f), do: true
  defp serial?(_, _), do: false

  defp default(v) when is_number(v) or is_boolean(v) or is_binary(v), do: v
  defp default(v) when is_atom(v) and v != nil, do: Atom.to_string(v)
  defp default(_), do: nil

  defp type(type), do: type |> Ecto.Type.type() |> plain()
  defp plain(:id), do: :bigint
  defp plain(:binary_id), do: :uuid
  defp plain(:string), do: :text
  defp plain({:map, _}), do: :map
  defp plain({:array, type}), do: {:array, plain(type)}
  defp plain(type), do: type

  # A table comes after those it refers to, as far as there is such an order.
  defp order([], _, done), do: Enum.reverse(done)

  defp order(left, wanted, done) do
    ready =
      Enum.find(left, hd(left), fn t -> not Enum.any?(wanted[t].columns, &(&1.ref && &1.ref.table in (left -- [t]))) end)

    order(left -- [ready], wanted, [ready | done])
  end

  # ------------------------------------------------------------------- compared

  defp alter(table, wanted, found, sqlite?) do
    by_name = Map.new(found.columns, &{&1.name, &1})

    {changes, notes} =
      wanted.columns
      |> Enum.map(fn c ->
        name = Atom.to_string(c.name)

        case by_name[name] do
          nil ->
            {[{:add, table, c}], []}

          is ->
            type? = sqlite? or same_type?(class(c.type), is.class)
            null? = c.null or not is.null
            refer? = c.ref == nil or name in found.references or not type?
            where = "#{table}.#{name}"

            fix =
              cond do
                type? and null? -> []
                sqlite? -> []
                true -> [{:modify, table, c, is}]
              end

            {fix ++ if(refer? or sqlite?, do: [], else: [{:refer, table, c}]),
             if(sqlite? and not null?, do: ["#{where} may be null, and its schema requires it"], else: []) ++
               if(sqlite? and not refer?, do: ["#{where} has no foreign key"], else: []) ++
               if(c.null and not is.null and c.default == nil and not is.default,
                 do: ["#{where} is NOT NULL, and its schema does not say required: true"],
                 else: []
               )}
        end
      end)
      |> Enum.unzip()

    known = Enum.map(wanted.columns, &Atom.to_string(&1.name))
    extra = for c <- found.columns, c.name not in known, do: "#{table}.#{c.name} is in no schema"
    {Enum.concat(changes), Enum.concat(notes) ++ extra}
  end

  defp same_type?(a, a), do: true
  # Embeds may be kept as an array of maps or as one map.
  defp same_type?(:map, {:array, :map}), do: true
  defp same_type?({:array, :map}, :map), do: true
  defp same_type?(_, _), do: false

  defp class(t) when t in [:bigint, :integer, :smallint], do: :integer
  defp class(t) when t in [:utc_datetime, :utc_datetime_usec, :naive_datetime, :naive_datetime_usec], do: :timestamp
  defp class(t) when t in [:time, :time_usec], do: :time
  defp class({:array, t}), do: {:array, class(t)}
  defp class(t), do: t

  # A unique index must be on the same columns; for speed, one that starts with them will do.
  defp indexed?(index, found) do
    columns = Enum.map(index.columns, &Atom.to_string/1)

    Enum.any?(found, fn is ->
      if index.unique,
        do: is.unique and Enum.sort(is.columns) == Enum.sort(columns) and is.partial == (index.where != nil),
        else: covers?(is, %{index | columns: columns}) or is.name == index.name
    end)
  end

  # The key alone finds the rows too: it belongs to one tenant.
  defp covers?(is, index) do
    partial? = Map.get(is, :partial, Map.get(is, :where) != nil)

    not partial? and
      (List.starts_with?(is.columns, index.columns) or List.starts_with?(is.columns, Enum.take(index.columns, -1)))
  end

  # ------------------------------------------------------------- what there is

  defp actual(repo, tables, false) do
    columns =
      rows(
        repo,
        """
        SELECT c.relname, a.attname, format_type(a.atttypid, NULL), a.attnotnull, a.atthasdef OR a.attidentity <> ''
        FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = current_schema() AND c.relkind IN ('r', 'p') AND a.attnum > 0 AND NOT a.attisdropped
          AND c.relname = ANY($1)
        ORDER BY a.attnum
        """,
        tables
      )

    references =
      rows(
        repo,
        """
        SELECT c.relname, a.attname
        FROM pg_constraint k JOIN pg_class c ON c.oid = k.conrelid JOIN pg_namespace n ON n.oid = c.relnamespace
          JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum = ANY(k.conkey)
        WHERE k.contype = 'f' AND n.nspname = current_schema() AND c.relname = ANY($1)
        """,
        tables
      )

    indexes =
      rows(
        repo,
        """
        SELECT c.relname, x.relname, i.indisunique, i.indpred IS NOT NULL,
          ARRAY(SELECT coalesce(a.attname::text, '(expression)')
                FROM unnest(i.indkey[0:i.indnkeyatts - 1]) WITH ORDINALITY AS k(attnum, place)
                LEFT JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = k.attnum AND k.attnum > 0
                ORDER BY k.place)
        FROM pg_index i JOIN pg_class c ON c.oid = i.indrelid JOIN pg_class x ON x.oid = i.indexrelid
          JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = current_schema() AND c.relname = ANY($1)
        """,
        tables
      )

    for {t, columns} <- Enum.group_by(columns, &hd/1), into: %{} do
      {t,
       %{
         columns:
           for [_, name, type, not_null, default] <- columns do
             %{name: name, sql: type, class: sql_class(type), null: not not_null, default: default}
           end,
         references: for([^t, name] <- references, do: name),
         indexes:
           for(
             [^t, name, unique, partial, on] <- indexes,
             do: %{name: name, unique: unique, partial: partial, columns: on}
           )
       }}
    end
  end

  defp actual(repo, tables, true) do
    # The names come from schemas, not from anybody's input; a pragma takes no parameter.
    pragma = fn name, arg -> rows(repo, "PRAGMA #{name}(\"#{String.replace(arg, "\"", "\"\"")}\")", nil) end

    for t <- tables, [_ | _] = columns <- [pragma.("table_info", t)], into: %{} do
      indexes =
        for [_, name, unique, _origin, partial] <- pragma.("index_list", t) do
          %{
            name: name,
            unique: unique == 1,
            partial: partial == 1,
            columns: for([_, _, c] <- pragma.("index_info", name), do: c)
          }
        end

      # An integer key is the table itself and has no index of its own.
      keys = for [_, name, _, _, _, pk] when pk > 0 <- columns, do: name

      {t,
       %{
         columns:
           for [_, name, type, not_null, default, pk] <- columns do
             %{name: name, sql: type, class: nil, null: not_null == 0 and pk == 0, default: default != nil}
           end,
         references: for([_, _, _, from | _] <- pragma.("foreign_key_list", t), do: from),
         indexes: [%{name: nil, unique: true, partial: false, columns: keys} | indexes]
       }}
    end
  end

  defp rows(repo, sql, tables), do: repo.query!(sql, List.wrap(tables && [tables]), log: false).rows

  defp sql_class(type) do
    cond do
      String.ends_with?(type, "[]") -> {:array, type |> String.replace_suffix("[]", "") |> sql_class()}
      type in ["bigint", "integer", "smallint"] -> :integer
      type in ["text", "citext", "character varying", "character"] -> :text
      type in ["double precision", "real"] -> :float
      type in ["jsonb", "json"] -> :map
      type == "numeric" -> :decimal
      type == "bytea" -> :binary
      String.starts_with?(type, "timestamp") -> :timestamp
      String.starts_with?(type, "time") -> :time
      type in ["uuid", "boolean", "date"] -> String.to_atom(type)
      true -> type
    end
  end

  # ------------------------------------------------------------------- written

  @doc "The source of a migration module that makes `changes`."
  def source(changes, module) do
    body = changes |> Enum.chunk_by(&together/1) |> Enum.map_join("\n\n", &block/1)

    code = """
    defmodule #{inspect(module)} do
      use Ecto.Migration

      def change do
        #{body}
      end
    end
    """

    # The words of a migration, written as Ecto's own generator and guides write them.
    words = [add: 2, add: 3, modify: 3, create: 1, create: 2, alter: 2, timestamps: 1]
    [Code.format_string!(code, locals_without_parens: words, line_length: 98), "\n"]
  end

  # Changes of the columns of one table share its `alter`.
  defp together({kind, table, _}) when kind in [:add, :refer], do: {:alter, table}
  defp together({:modify, table, _, _}), do: {:alter, table}
  defp together(other), do: other

  defp block([{:create, table, columns}]) do
    [key | rest] = columns
    plain_key? = key.serial and key.name == :id
    {stamps, rest} = if plain_key?, do: stamps(rest), else: stamps(columns)
    options = if plain_key?, do: "", else: ", primary_key: false"
    lines = Enum.map(rest, &add(&1, true)) ++ stamps
    "create table(#{inspect(String.to_atom(table))}#{options}) do\n#{Enum.join(lines, "\n")}\nend"
  end

  defp block([{:index, table, index}]) do
    kind = if index.unique, do: "unique_index", else: "index"
    usual = Enum.join([table | index.columns] ++ ["index"], "_")

    options =
      if(index.where, do: ", where: #{inspect(index.where)}", else: "") <>
        if(index.name != usual, do: ", name: #{inspect(index.name)}", else: "")

    "create #{kind}(#{inspect(String.to_atom(table))}, #{inspect(index.columns)}#{options})"
  end

  defp block([first | _] = changes) do
    lines =
      Enum.map(changes, fn
        {:add, _, c} -> add(c, false)
        {:refer, _, c} -> "modify #{inspect(c.name)}, #{reference(c)}, from: #{inspect(c.type)}"
        {:modify, _, c, is} -> modify(c, is)
      end)

    "alter table(#{inspect(String.to_atom(elem(first, 1)))}) do\n#{Enum.join(lines, "\n")}\nend"
  end

  defp stamps(columns) do
    case Enum.filter(columns, &(&1.name in [:inserted_at, :updated_at] and not &1.null)) do
      [%{type: type}, %{type: type}] = both -> {["timestamps(type: #{inspect(type)})"], columns -- both}
      _ -> {[], columns}
    end
  end

  defp add(c, new_table?) do
    type = if c.serial and c.pk, do: ":bigserial", else: if(c.ref, do: reference(c), else: inspect(c.type))

    options =
      cond do
        c.pk -> ", primary_key: true"
        c.null -> ""
        # The rows there already need a value.
        not new_table? and c.default != nil -> ", null: false, default: #{inspect(c.default)}"
        true -> ", null: false"
      end

    warning =
      if new_table? or c.null or c.default != nil,
        do: "",
        else: "# Fails while the table has rows: they have no value.\n"

    "#{warning}add #{inspect(c.name)}, #{type}#{options}"
  end

  defp modify(c, is) do
    from = if same_type?(class(c.type), is.class), do: inspect(c.type), else: known(is.class)
    warning = if c.null or not is.null, do: "", else: "# Fails while a row has none.\n"
    null = if c.null, do: "", else: ", null: false"
    "#{warning}modify #{inspect(c.name)}, #{inspect(c.type)}#{null}, from: {#{from}, null: #{is.null}}"
  end

  # The name Ecto has for a type the database has.
  defp known(:timestamp), do: ":utc_datetime"
  defp known(class) when is_binary(class), do: inspect(String.to_atom(class))
  defp known(class), do: inspect(class)

  defp reference(c) do
    column = if c.ref.column == :id, do: "", else: ", column: #{inspect(c.ref.column)}"
    type = if c.type == :bigint, do: "", else: ", type: #{inspect(c.type)}"
    "references(#{inspect(String.to_atom(c.ref.table))}#{column}#{type})"
  end
end
