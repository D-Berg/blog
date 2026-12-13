[
  (if_statement)
  (for_numeric_statement)
  (for_generic_statement)
  (while_statement)
  (do_statement)
  (local_function_declaration)
  (function_declaration)
  (function_definition)
  (table_constructor)
  (lsx_element)
  (lsx_fragment)
] @indent.begin

[
  "end"
  "else"
  "elseif"
  "}"
  (lsx_closing_element)
  (lsx_fragment_close)
] @indent.branch

[
  "end"
  "}"
  (lsx_closing_element)
  (lsx_fragment_close)
] @indent.end
