; Lua keywords
[
  "local"
  "function"
  "end"
  "return"
  "if"
  "then"
  "elseif"
  "else"
  "for"
  "in"
  "do"
  "while"
] @keyword

(break_statement) @keyword

[
  "and"
  "or"
  "not"
] @keyword.operator

; Literals & constants
(nil) @constant.builtin
(boolean) @boolean
(number) @number
(string) @string
(vararg) @variable.builtin
(comment) @comment

; Functions & methods
(local_function_declaration
  name: (identifier) @function)

(function_declaration
  name: (function_name
    (identifier) @function))

(function_call
  name: (prefix_expression
    (identifier) @function.call))

(function_call
  name: (prefix_expression
    (dot_index_expression
      field: (identifier) @function.call)))

(function_call
  method: (identifier) @function.method.call)

(parameters
  (identifier) @variable.parameter)

(dot_index_expression
  field: (identifier) @property)

(field
  name: (identifier) @property)

; Operators & punctuation
[
  "+"
  "-"
  "*"
  "/"
  "//"
  "%"
  "^"
  "#"
  "=="
  "~="
  "<="
  ">="
  "<"
  ">"
  "="
  ".."
  "&"
  "|"
  "~"
  "<<"
  ">>"
] @operator

[
  "("
  ")"
  "{"
  "}"
  "["
  "]"
] @punctuation.bracket

[
  ","
  ";"
  "."
  ":"
] @punctuation.delimiter

; LSX markup
(lsx_tag_name) @tag
(lsx_component_name) @type
(lsx_attribute_name) @tag.attribute
(lsx_attribute_string) @string
(lsx_doctype) @tag.builtin
(lsx_html_comment) @comment

[
  "<"
  ">"
  "</"
  "/>"
  (lsx_fragment_open)
  (lsx_fragment_close)
] @tag.delimiter

(lsx_expression
  "{" @punctuation.special
  "}" @punctuation.special)
