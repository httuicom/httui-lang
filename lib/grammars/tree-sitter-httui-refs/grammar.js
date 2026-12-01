/**
 * Tree-sitter grammar for httui reference syntax.
 *
 * Recognizes {{alias.path[0].nested}} forms embedded in arbitrary text.
 * This grammar is canonical for semantic analysis: the OCaml language
 * layer (in httui-lang/lib) and the TUI client consume the concrete
 * syntax tree produced here.
 *
 * Coverage:
 *   {{alias}}
 *   {{alias.path}}
 *   {{alias.path.nested}}
 *   {{alias.path[0]}}
 *   {{alias.path.0.nested}}
 *   {{ENV_VAR}}
 *   {{$prev.path}}
 *   {{notes/api/auth.md/login.response.body}}   (block of another note)
 *
 * Sync contract: the Lezer counterpart in
 * grammars-lezer/lezer-httui-refs/ emits a lexical coarsening of these
 * tokens (every Lezer token maps to a span here with an equal or more
 * generic kind). Cross-grammar corpus tests enforce alignment.
 */

module.exports = grammar({
  name: "httui_refs",

  rules: {
    source_file: ($) => repeat(choice($.ref, $.text)),

    ref: ($) => seq("{{", optional($.ref_body), "}}"),

    ref_body: ($) =>
      choice(
        seq($.note_path, $.identifier, optional($.dot_path)),
        seq(choice($.identifier, $.prev), optional($.dot_path)),
      ),

    // Vault-relative path of another note, trailing slash included. One
    // token so the longest match decides: the path must end in `.md/`,
    // which a plain ref never contains (its body has no `/`), so
    // `{{req.response.md}}` stays a plain ref. Maximal munch makes the
    // LAST `.md/` the separator — aliases never contain `/`.
    note_path: ($) => /([^\s{}\/]+\/)*[^\s{}\/]+\.md\//,

    dot_path: ($) => repeat1(seq(".", $.path_segment)),

    path_segment: ($) =>
      seq(choice($.identifier, $.number), optional($.index_access)),

    prev: ($) => "$prev",

    index_access: ($) => seq("[", $.number, "]"),

    identifier: ($) => /[a-zA-Z_][a-zA-Z0-9_]*/,

    number: ($) => /[0-9]+/,

    // Any run of characters that does not open a ref. A single `{` not
    // followed by `{` stays inside text; `{{` is the only ref opener.
    // The lower precedence keeps `{{` winning over text when both could
    // start at the same position.
    text: ($) => token(prec(-1, /([^{]|\{[^{])+/)),
  },
});
