words = for word <- [:index, :get, :post, :patch, :delete], arity <- [1, 2], do: {word, arity}
locals_without_parens = words ++ [route: 3, route: 4, base: 2, base: 3]

[
  import_deps: [:roost],
  inputs: ["{mix,.formatter}.exs", "{lib,test,scripts}/**/*.{ex,exs}"],
  line_length: 120,
  locals_without_parens: locals_without_parens,
  export: [locals_without_parens: locals_without_parens]
]
