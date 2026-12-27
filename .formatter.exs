locals_without_parens = [
  fact: 2,
  predicate: 2,
  defoperation: 2,
  defoperation: 3,
  derive: 3,
  derive: 4,
  permit: 2,
  forbid: 2,
  hide: 2,
  unique: 1,
  unique: 2,
  index: 1,
  index: 2,
  read: 2,
  read: 3,
  create: 3,
  update: 3,
  delete: 2,
  delete: 3,
  transition: 4
]

# stream_data's macros, in the property tests.
property_tests = [all: :*, check: 1, check: 2, gen: 1, gen: 2, property: 1, property: 2]

[
  inputs: ["{mix,.formatter}.exs", "{config,lib,test}/**/*.{ex,exs}"],
  line_length: 120,
  locals_without_parens: locals_without_parens ++ property_tests,
  export: [locals_without_parens: locals_without_parens]
]
