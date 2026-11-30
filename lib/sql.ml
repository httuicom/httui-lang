(* SQL CST access via the vendored tree-sitter-sql grammar: parsing and a
   light walk over the named nodes, shared by semantic tokens and the
   ref-vs-column type check. Offsets are byte offsets into the parsed SQL
   text. Also home of the column schema and dialect types every SQL analysis
   shares. *)

type node = { kind : string; start_ : int; stop_ : int }

let parse source = Sql_grammar.parse source

let named_children node =
  let rec go i acc =
    if i < 0 then acc
    else
      match Tree_sitter.Node.child node i with
      | Some c when Tree_sitter.Node.is_named c -> go (i - 1) (c :: acc)
      | _ -> go (i - 1) acc
  in
  go (Tree_sitter.Node.child_count node - 1) []

(* Pre-order walk yielding every named node as {kind; start_; stop_}. The
   base shifts byte offsets so callers embedding SQL inside a larger document
   (a ```db-* fence) get doc-absolute positions. *)
let walk ?(base = 0) source =
  let tree = parse source in
  let root = Tree_sitter.Tree.root_node tree in
  let out = ref [] in
  let rec go node =
    (if Tree_sitter.Node.is_named node then
       let kind = Tree_sitter.Node.kind node in
       out :=
         {
           kind;
           start_ = base + Tree_sitter.Node.start_byte node;
           stop_ = base + Tree_sitter.Node.end_byte node;
         }
         :: !out);
    List.iter go (named_children node)
  in
  go root;
  List.rev !out

(* Distinct node kinds present in [source] — used by tests/diagnostics to
   confirm the grammar resolves the expected structure. *)
let kinds source =
  walk source |> List.map (fun n -> n.kind) |> List.sort_uniq compare

(* Column/table schema supplied by the caller (the LSP reads it from the
   app's introspection cache), so every SQL analysis stays a pure, testable
   function over a known schema. *)
type column = { name : string; data_type : string option }
type table = { schema : string option; name : string; columns : column list }

(* The dialect named by a db fence: [db-postgres] / [db-mysql] /
   [db-sqlite]; a bare [db] (or any other suffix) is generic SQL. *)
type dialect = Postgres | Mysql | Sqlite | Generic

let dialect_of_lang = function
  | "db-postgres" -> Postgres
  | "db-mysql" -> Mysql
  | "db-sqlite" -> Sqlite
  | _ -> Generic
