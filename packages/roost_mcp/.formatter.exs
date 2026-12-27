locals_without_parens = [tool: 1, tool: 2]

[
  import_deps: [:roost],
  inputs: ["{mix,.formatter}.exs", "{lib,test}/**/*.{ex,exs}"],
  line_length: 120,
  locals_without_parens: locals_without_parens,
  export: [locals_without_parens: locals_without_parens]
]
