# Migrations written from schemas, run on both databases, and what a unique value answers.
defmodule Roost.MigrationTest.Schemas do
  defmodule Shelf do
    use Roost.Schema, tenant: :tenant_id, id: :uuid_v7

    schema "gen_shelves" do
      field(:name, :string, required: true)
      belongs_to(:best, Roost.MigrationTest.Schemas.Book)
    end

    unique :name, message: "is on another shelf"
    permit :all, true
  end

  defmodule Book do
    use Roost.Schema, tenant: :tenant_id, id: :uuid_v7

    schema "gen_books" do
      field(:title, :string, required: true)
      field(:state, Ecto.Enum, values: [:in, :out], default: :in)
      field(:pages, :integer)
      field(:price, :decimal)
      field(:score, :float)
      field(:tags, {:array, :string})
      field(:readers, {:array, Ecto.UUID})
      field(:extra, :map)
      field(:cover, :binary)
      field(:day, :date)
      field(:lent?, :boolean, default: false, source: :lent)
      field(:slug, :string)
      belongs_to(:shelf, Shelf)
      timestamps()
      derive :long?, :boolean, pages > 300
    end

    unique [:shelf_id, :title]
    unique :slug, where: "state = 'in'", tenant: false, name: :one_slug
    index :state
    permit :all, true
  end

  defmodule Reader do
    use Roost.Schema, id: :id

    schema "gen_readers" do
      field(:name, :string)
      field(:seen_at, :utc_datetime_usec)
    end

    permit :read, true
  end
end

for {repo, name, tags} <- [
      {Roost.Test.SqliteRepo, Roost.MigrationTest.Sqlite, []},
      {Roost.Test.PgRepo, Roost.MigrationTest.Postgres, [:postgres]}
    ] do
  defmodule Module.concat(name, Library) do
    use Roost.Domain, repo: repo
    alias Roost.MigrationTest.Schemas.{Book, Shelf}
    create :add_shelf, Shelf, accept: [:name]
    update :rename_shelf, Shelf, accept: [:name]
    create :add_book, Book, accept: [:title, :shelf_id, :slug]
    @link [link: [type: :string, required: true, min_length: 2]]
    create :catalog, Book, accept: [:title], args: @link, set: [slug: arg.link]
    update :recatalog, Book, accept: [:title], args: @link, set: [slug: arg.link]
    update :relink, Book, args: @link, set: [slug: arg.link]
  end

  defmodule name do
    use ExUnit.Case, async: false
    for tag <- tags, do: @moduletag(tag)
    alias Roost.Migration
    alias Roost.MigrationTest.Schemas.{Book, Reader, Shelf}

    @repo repo
    @library Module.concat(name, Library)
    @all [Book, Reader, Shelf]
    @postgres tags != []
    @scope %{actor: nil, tenant: Ecto.UUID.generate()}

    setup do
      drop()
      on_exit(&drop/0)
    end

    defp drop do
      if @postgres do
        @repo.query!("DROP TABLE IF EXISTS gen_books, gen_shelves, gen_readers CASCADE")
      else
        @repo.query!("PRAGMA foreign_keys = OFF")
        for t <- ~w(gen_books gen_shelves gen_readers), do: @repo.query!("DROP TABLE IF EXISTS #{t}")
        @repo.query!("PRAGMA foreign_keys = ON")
      end

      :ok
    end

    # Runs what is planned, as the file on disk would, and returns its source.
    defp migrate(schemas) do
      %{changes: changes} = Migration.plan(@repo, schemas)
      version = 1 + System.unique_integer([:positive, :monotonic])
      module = Module.concat([@repo, "Migrations", "Gen#{version}"])
      source = changes |> Migration.source(module) |> IO.iodata_to_binary()
      [{^module, _}] = Code.compile_string(source)
      :ok = Ecto.Migrator.up(@repo, version, module, log: false)
      source
    end

    test "new tables hold all that the schemas declare, and nothing is left to do" do
      source = migrate(@all)
      assert source =~ "create table(:gen_readers) do"
      assert source =~ "add :title, :text, null: false"
      assert source =~ "add :lent, :boolean"
      assert source =~ "add :tenant_id, :uuid, null: false"
      assert source =~ "timestamps(type: :utc_datetime)"
      assert source =~ "create unique_index(:gen_books, [:tenant_id, :shelf_id, :title])"
      assert source =~ ~s|create unique_index(:gen_books, [:slug], where: "state = 'in'", name: "one_slug")|
      # The unique index on the shelf and title finds the books of a shelf too.
      refute source =~ "index(:gen_books, [:tenant_id, :shelf_id])"
      assert source =~ "create index(:gen_shelves, [:tenant_id, :best_id])"
      refute source =~ "long"

      assert Migration.plan(@repo, @all) == %{changes: [], notes: []}
    end

    test "a column, a reference and an index that are missing are added" do
      @repo.query!("CREATE TABLE gen_shelves (id uuid PRIMARY KEY, tenant_id uuid NOT NULL, name text, old text)")
      %{changes: changes, notes: notes} = Migration.plan(@repo, [Shelf])
      assert "gen_shelves.old is in no schema" in notes

      if @postgres do
        assert [{:add, _, %{name: :best_id}} | _] = Enum.filter(changes, &(elem(&1, 0) == :add))
        assert [{:modify, _, %{name: :name}, _}] = Enum.filter(changes, &(elem(&1, 0) == :modify))
        assert source = migrate([Shelf, Book])
        assert source =~ "# Fails while a row has none."
        assert source =~ "modify :name, :text, null: false, from: {:text, null: true}"
        assert Migration.plan(@repo, [Shelf, Book]).changes == []
      else
        assert "gen_shelves.name may be null, and its schema requires it" in notes
      end
    end

    if @postgres do
      test "a type that differs is changed, and one that is only wider or narrower is not" do
        @repo.query!("CREATE TABLE gen_readers (id serial PRIMARY KEY, name varchar(20), seen_at text NOT NULL)")

        %{changes: changes, notes: notes} = Migration.plan(@repo, [Reader])
        assert [{:modify, "gen_readers", %{name: :seen_at}, _}] = changes
        assert notes == ["gen_readers.seen_at is NOT NULL, and its schema does not say required: true"]

        assert changes |> Migration.source(X) |> to_string() =~
                 "modify :seen_at, :utc_datetime_usec, from: {:text, null: false}"
      end
    end

    test "a value that is taken is an error on its field, in a create and in an update" do
      migrate(@all)
      assert {:ok, a} = @library.add_shelf(@scope, %{name: "a"})
      assert {:ok, b} = @library.add_shelf(@scope, %{name: "b"})
      assert {:error, %Ecto.Changeset{} = cs} = @library.add_shelf(@scope, %{name: "a"})
      assert [name: {"is on another shelf", _}] = cs.errors
      assert {:error, %Ecto.Changeset{action: :update} = cs} = @library.rename_shelf(@scope, b.id, %{name: "a"})
      assert [name: {"is on another shelf", [constraint: :unique, constraint_name: _]}] = cs.errors
      assert {:ok, _} = @library.rename_shelf(@scope, b.id, %{name: "c"})

      # Another tenant has names of its own.
      assert {:ok, _} = @library.add_shelf(%{@scope | tenant: Ecto.UUID.generate()}, %{name: "a"})

      assert {:ok, _} = @library.add_book(@scope, %{title: "t", shelf_id: a.id, slug: "s"})
      assert {:error, cs} = @library.add_book(@scope, %{title: "t", shelf_id: a.id})
      assert [shelf_id: {"has already been taken", _}] = cs.errors
      assert {:error, cs} = @library.add_book(@scope, %{title: "u", shelf_id: a.id, slug: "s"})
      assert [slug: {"has already been taken", _}] = cs.errors
    end

    test "a database uniqueness error keeps the submitted form" do
      migrate(@all)
      assert {:ok, _} = @library.add_book(@scope, %{title: "First", slug: "taken"})
      assert {:ok, second} = @library.add_book(@scope, %{title: "Second", slug: "free"})

      for op <- [:catalog, :recatalog, :relink] do
        params = if op == :relink, do: %{"link" => "taken"}, else: %{"link" => "taken", "title" => "Edited"}
        preview = @library.changeset(op, @scope, params)
        assert preview.valid?
        args = if op == :catalog, do: [@scope, params], else: [@scope, second.id, params]
        assert {:error, cs} = apply(@library, op, args)
        assert [slug: {"has already been taken", _}] = cs.errors
        refute cs.valid?
        assert cs.action == if(op == :catalog, do: :insert, else: :update)
        assert cs.params == preview.params
        assert cs.types == preview.types
        assert cs.required == preview.required
        assert cs.data == preview.data
        assert cs.changes == preview.changes
        assert %Book{title: "Second", slug: "free"} = @repo.get!(Book, second.id, trusted: true)
      end
    end
  end
end

defmodule Roost.MigrationTest.Declarations do
  use ExUnit.Case, async: true

  test "an index that could not be made does not compile" do
    for {line, message} <- [
          {"unique :nope", "has no field nope"},
          {"unique []", "names at least one field"},
          {"index :name, message: \"x\"", "unknown keys [:message]"}
        ] do
      body = "use Roost.Schema\nschema \"x\" do\nfield :name, :string\nend\n" <> line
      assert Roost.Test.CompileError.message(body) =~ message
    end
  end
end
