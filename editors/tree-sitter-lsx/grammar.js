/**
 * @file Tree-sitter grammar for Twig LSX (Lua + embedded HTML/JSX tags)
 * @license MIT
 */

/// <reference types="tree-sitter-cli/dsl" />
// @ts-check

const PREC = {
  OR: 1,
  AND: 2,
  COMPARE: 3,
  BIT_OR: 4,
  BIT_XOR: 5,
  BIT_AND: 6,
  SHIFT: 7,
  CONCAT: 8,
  ADD: 9,
  MUL: 10,
  UNARY: 11,
  POW: 12,
  CALL: 13,
};

module.exports = grammar({
  name: "lsx",

  extras: ($) => [/[ \t\r\n]/, $.comment],

  word: ($) => $.identifier,

  conflicts: ($) => [
    [$._statement, $.prefix_expression],
  ],

  rules: {
    chunk: ($) =>
      seq(
        repeat($._statement),
        optional($.return_statement)
      ),

    _statement: ($) =>
      choice(
        ";",
        $.local_declaration,
        $.local_function_declaration,
        $.function_declaration,
        $.assignment_statement,
        $.function_call,
        $.if_statement,
        $.for_numeric_statement,
        $.for_generic_statement,
        $.while_statement,
        $.do_statement,
        $.break_statement
      ),

    block: ($) =>
      choice(
        seq(repeat1($._statement), optional($.return_statement)),
        $.return_statement
      ),

    return_statement: ($) =>
      prec.right(seq(
        "return",
        optional(commaSep1($._expression)),
        optional(";")
      )),

    break_statement: (_) => "break",

    do_statement: ($) => seq("do", optional($.block), "end"),

    while_statement: ($) =>
      seq("while", field("condition", $._expression), "do", optional($.block), "end"),

    if_statement: ($) =>
      seq(
        "if",
        field("condition", $._expression),
        "then",
        optional($.block),
        repeat($.elseif_clause),
        optional($.else_clause),
        "end"
      ),

    elseif_clause: ($) =>
      seq("elseif", field("condition", $._expression), "then", optional($.block)),

    else_clause: ($) => seq("else", optional($.block)),

    for_numeric_statement: ($) =>
      seq(
        "for",
        field("name", $.identifier),
        "=",
        field("start", $._expression),
        ",",
        field("stop", $._expression),
        optional(seq(",", field("step", $._expression))),
        "do",
        optional($.block),
        "end"
      ),

    for_generic_statement: ($) =>
      seq(
        "for",
        commaSep1($.identifier),
        "in",
        commaSep1($._expression),
        "do",
        optional($.block),
        "end"
      ),

    local_declaration: ($) =>
      prec.right(seq(
        "local",
        commaSep1($.identifier),
        optional(seq("=", commaSep1($._expression)))
      )),

    local_function_declaration: ($) =>
      seq(
        "local",
        "function",
        field("name", $.identifier),
        $.parameters,
        optional($.block),
        "end"
      ),

    function_declaration: ($) =>
      seq(
        "function",
        field("name", $.function_name),
        $.parameters,
        optional($.block),
        "end"
      ),

    function_name: ($) =>
      seq(
        $.identifier,
        repeat(seq(".", $.identifier)),
        optional(seq(":", $.identifier))
      ),

    parameters: ($) =>
      seq(
        "(",
        optional(
          choice(
            $.vararg,
            seq(commaSep1($.identifier), optional(seq(",", $.vararg)))
          )
        ),
        ")"
      ),

    assignment_statement: ($) =>
      prec.right(seq(
        commaSep1($.variable),
        "=",
        commaSep1($._expression)
      )),

    variable: ($) =>
      choice(
        $.identifier,
        $.dot_index_expression,
        $.bracket_index_expression
      ),

    _expression: ($) =>
      choice(
        $.nil,
        $.boolean,
        $.number,
        $.string,
        $.vararg,
        $.function_definition,
        $.table_constructor,
        $.prefix_expression,
        $.unary_expression,
        $.binary_expression,
        $.lsx_element,
        $.lsx_fragment
      ),

    prefix_expression: ($) =>
      choice(
        $.identifier,
        $.dot_index_expression,
        $.bracket_index_expression,
        $.function_call,
        $.parenthesized_expression
      ),

    parenthesized_expression: ($) => seq("(", $._expression, ")"),

    dot_index_expression: ($) =>
      prec.left(PREC.CALL, seq(
        field("table", $.prefix_expression),
        ".",
        field("field", $.identifier)
      )),

    bracket_index_expression: ($) =>
      prec.left(PREC.CALL, seq(
        field("table", $.prefix_expression),
        "[",
        field("index", $._expression),
        "]"
      )),

    function_call: ($) =>
      prec.left(PREC.CALL, choice(
        seq(
          field("name", $.prefix_expression),
          field("arguments", $.arguments)
        ),
        seq(
          field("object", $.prefix_expression),
          ":",
          field("method", $.identifier),
          field("arguments", $.arguments)
        )
      )),

    arguments: ($) =>
      choice(
        seq("(", optional(commaSep1($._expression)), ")"),
        $.table_constructor,
        $.string
      ),

    function_definition: ($) =>
      seq("function", $.parameters, optional($.block), "end"),

    table_constructor: ($) =>
      seq(
        "{",
        optional(
          seq(
            $.field,
            repeat(seq(choice(",", ";"), $.field)),
            optional(choice(",", ";"))
          )
        ),
        "}"
      ),

    field: ($) =>
      choice(
        seq("[", field("key", $._expression), "]", "=", field("value", $._expression)),
        seq(field("name", $.identifier), "=", field("value", $._expression)),
        $._expression
      ),

    unary_expression: ($) =>
      prec.right(PREC.UNARY, seq(
        field("operator", choice("not", "#", "-", "~")),
        field("operand", $._expression)
      )),

    binary_expression: ($) => {
      /** @type {[number, string, "left"|"right"][]} */
      const table = [
        [PREC.OR, "or", "left"],
        [PREC.AND, "and", "left"],
        [PREC.COMPARE, "<", "left"],
        [PREC.COMPARE, ">", "left"],
        [PREC.COMPARE, "<=", "left"],
        [PREC.COMPARE, ">=", "left"],
        [PREC.COMPARE, "~=", "left"],
        [PREC.COMPARE, "==", "left"],
        [PREC.BIT_OR, "|", "left"],
        [PREC.BIT_XOR, "~", "left"],
        [PREC.BIT_AND, "&", "left"],
        [PREC.SHIFT, "<<", "left"],
        [PREC.SHIFT, ">>", "left"],
        [PREC.CONCAT, "..", "right"],
        [PREC.ADD, "+", "left"],
        [PREC.ADD, "-", "left"],
        [PREC.MUL, "*", "left"],
        [PREC.MUL, "/", "left"],
        [PREC.MUL, "//", "left"],
        [PREC.MUL, "%", "left"],
        [PREC.POW, "^", "right"],
      ];

      return choice(
        ...table.map(([precedence, operator, assoc]) => {
          const fn = assoc === "right" ? prec.right : prec.left;
          return fn(
            precedence,
            seq(
              field("left", $._expression),
              field("operator", operator),
              field("right", $._expression)
            )
          );
        })
      );
    },

    // --- LSX markup ---

    lsx_fragment: ($) =>
      seq(
        $.lsx_fragment_open,
        repeat($._lsx_child),
        $.lsx_fragment_close
      ),

    lsx_fragment_open: (_) => token("<>"),
    lsx_fragment_close: (_) => token("</>"),

    lsx_doctype: (_) => token(/<![dD][oO][cC][tT][yY][pP][eE][^>]*>/),

    lsx_html_comment: (_) => token(/<!--([^-]|-[^-]|--[^>])*-->/),

    lsx_element: ($) =>
      choice(
        $.lsx_self_closing_element,
        seq(
          $.lsx_opening_element,
          repeat($._lsx_child),
          $.lsx_closing_element
        )
      ),

    lsx_self_closing_element: ($) =>
      seq(
        "<",
        field("name", choice($.lsx_component_name, $.lsx_tag_name)),
        repeat($.lsx_attribute),
        "/>"
      ),

    lsx_opening_element: ($) =>
      seq(
        "<",
        field("name", choice($.lsx_component_name, $.lsx_tag_name)),
        repeat($.lsx_attribute),
        ">"
      ),

    lsx_closing_element: ($) =>
      seq(
        "</",
        field("name", choice($.lsx_component_name, $.lsx_tag_name)),
        ">"
      ),

    // Uppercase tag names denote custom Lua components (e.g. <Status />).
    lsx_component_name: (_) => token.immediate(/[A-Z][A-Za-z0-9_-]*/),
    lsx_tag_name: (_) => token.immediate(/[a-z][A-Za-z0-9_-]*/),

    lsx_attribute: ($) =>
      seq(
        field("name", $.lsx_attribute_name),
        optional(
          seq(
            "=",
            field("value", choice($.lsx_attribute_string, $.lsx_expression))
          )
        )
      ),

    lsx_attribute_name: (_) => /[A-Za-z_:][A-Za-z0-9_:-]*/,

    lsx_attribute_string: (_) =>
      choice(
        token(seq('"', repeat(choice(/[^"\\]/, /\\./)), '"')),
        token(seq("'", repeat(choice(/[^'\\]/, /\\./)), "'"))
      ),

    _lsx_child: ($) =>
      choice(
        $.lsx_doctype,
        $.lsx_html_comment,
        $.lsx_element,
        $.lsx_fragment,
        $.lsx_expression,
        $.lsx_text
      ),

    lsx_expression: ($) => seq("{", $._expression, "}"),

    lsx_text: (_) => /[^<>{}]+/,

    // --- Lua lexical tokens ---

    nil: (_) => "nil",
    boolean: (_) => choice("true", "false"),
    vararg: (_) => "...",

    number: (_) =>
      token(
        choice(
          /0[xX][0-9a-fA-F]+(\.[0-9a-fA-F]*)?([pP][+-]?[0-9]+)?/,
          /[0-9]+(\.[0-9]*)?([eE][+-]?[0-9]+)?/,
          /\.[0-9]+([eE][+-]?[0-9]+)?/
        )
      ),

    string: (_) =>
      choice(
        token(seq('"', repeat(choice(/[^"\\\n]/, /\\./)), '"')),
        token(seq("'", repeat(choice(/[^'\\\n]/, /\\./)), "'")),
        token(seq("[[", repeat(choice(/[^\]]/, /\][^\]]/)), "]]"))
      ),

    comment: (_) =>
      token(
        choice(
          seq("--[[", repeat(choice(/[^\]]/, /\][^\]]/)), "]]"),
          seq("--", /[^\n]*/)
        )
      ),

    identifier: (_) => /[A-Za-z_][A-Za-z0-9_]*/,
  },
});

/**
 * @param {RuleOrLiteral} rule
 */
function commaSep1(rule) {
  return seq(rule, repeat(seq(",", rule)));
}
