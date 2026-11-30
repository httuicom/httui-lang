(lang dune 3.10)
(name httui_lang)
(version 0.2.7)
(license MIT)
(authors "João Ferreira <joao@httui.com>")
(maintainers "João Ferreira <joao@httui.com>")
(homepage "https://httui.com")
(source (github httuicom/httui-lang))
(documentation "https://github.com/httuicom/httui-lang#readme")

(generate_opam_files true)

(package
 (name httui_lang)
 (synopsis "Language layer for httui — parsing, semantics, type inference")
 (description "Tree-sitter and Lezer grammars, semantic analysis, type inference, and LSP support for httui executable blocks and references.")
 (depends
  (ocaml (>= 5.1.0))
  dune
  (tree-sitter (>= 0.1.0))
  (lsp (and (>= 1.25.0) (< 1.26.0)))
  (jsonrpc (and (>= 1.25.0) (< 1.26.0)))
  (yojson (and (>= 3.0.0) (< 4.0.0)))
  (caqti (and (>= 2.1.0) (< 3.0.0)))
  (caqti-driver-sqlite3 (and (>= 2.1.0) (< 3.0.0)))
  (toml (and (>= 7.0.0) (< 8.0.0)))
  (uri (and (>= 4.2.0) (< 5.0.0)))))
