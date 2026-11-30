(* Schema-aware SQL completion for db blocks. A lexical scan of the
   statement around the cursor decides what the slot asks for — a table
   name, the columns behind a qualifier, or an open expression — and every
   candidate for that slot is returned. Filtering and ranking against the
   partial word under the cursor are left to the client: fuzzy matching is
   a client concern, and a strict prefix test here would hide candidates it
   could still match.

   Lexical rather than CST-based on purpose: completion runs on half-typed
   statements, where a tree-sitter parse is mostly ERROR nodes. *)

type kind = Keyword | Function | Table | Column | Schema
type item = { label : string; kind : kind; detail : string option }

(* --- lexer ---------------------------------------------------------------- *)

type tok =
  | Word of string  (** bare identifier or keyword *)
  | Quoted of string  (** ["name"] or [`name`], without the quotes *)
  | Dot
  | Comma
  | Lparen
  | Rparen
  | Semi
  | Other  (** literals, operators, refs — anything that is a value *)

type token = { tok : tok; start_ : int; stop_ : int }

(* Spans the cursor cannot complete in: string literals, comments and
   [{{refs}}]. [closed] is false when the span runs to its natural end
   without a closing delimiter (line comment, unterminated literal), so a
   cursor at that end is still inside. *)
type dead = { d_start : int; d_stop : int; closed : bool }

let is_ident_start c =
  (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c = '_'

let is_ident_char c = is_ident_start c || (c >= '0' && c <= '9') || c = '$'
let is_digit c = c >= '0' && c <= '9'

let find_from text i needle =
  let n = String.length text and k = String.length needle in
  let rec go j =
    if j + k > n then None
    else if String.sub text j k = needle then Some j
    else go (j + 1)
  in
  go i

let eol_from text i =
  match String.index_from_opt text i '\n' with
  | Some j -> j
  | None -> String.length text

let lex ~dialect text =
  let n = String.length text in
  let toks = ref [] and dead = ref [] in
  let push tok s e = toks := { tok; start_ = s; stop_ = e } :: !toks in
  let mark s e closed = dead := { d_start = s; d_stop = e; closed } :: !dead in
  (* quoted run starting at [s] (on the opening [q]); a doubled [q] is an
     escaped quote, and MySQL also escapes with a backslash inside
     strings. Returns (stop, closed). *)
  let quoted_run s q ~backslash =
    let rec go j =
      if j >= n then (n, false)
      else if text.[j] = q then
        if j + 1 < n && text.[j + 1] = q then go (j + 2) else (j + 1, true)
      else if backslash && text.[j] = '\\' && j + 1 < n then go (j + 2)
      else go (j + 1)
    in
    go (s + 1)
  in
  let i = ref 0 in
  while !i < n do
    let s = !i in
    let c = text.[s] in
    if c = ' ' || c = '\t' || c = '\n' || c = '\r' then incr i
    else if c = '-' && s + 1 < n && text.[s + 1] = '-' then begin
      let e = eol_from text s in
      mark s e false;
      i := e
    end
    else if c = '/' && s + 1 < n && text.[s + 1] = '*' then
      begin match find_from text (s + 2) "*/" with
      | Some j ->
          mark s (j + 2) true;
          i := j + 2
      | None ->
          mark s n false;
          i := n
      end
    else if c = '{' && s + 1 < n && text.[s + 1] = '{' then begin
      (* a ref is a value; an unclosed one ends with its line *)
      let eol = eol_from text s in
      match find_from text (s + 2) "}}" with
      | Some j when j < eol ->
          mark s (j + 2) true;
          push Other s (j + 2);
          i := j + 2
      | _ ->
          mark s eol false;
          push Other s eol;
          i := eol
    end
    else if c = '\'' then begin
      let e, closed = quoted_run s '\'' ~backslash:(dialect = Sql.Mysql) in
      mark s e closed;
      push Other s e;
      i := e
    end
    else if c = '"' || c = '`' then begin
      let e, closed = quoted_run s c ~backslash:false in
      if closed then push (Quoted (String.sub text (s + 1) (e - s - 2))) s e
      else mark s e false;
      i := e
    end
    else if is_ident_start c then begin
      let j = ref (s + 1) in
      while !j < n && is_ident_char text.[!j] do
        incr j
      done;
      push (Word (String.sub text s (!j - s))) s !j;
      i := !j
    end
    else if is_digit c then begin
      let j = ref (s + 1) in
      while !j < n && (is_ident_char text.[!j] || text.[!j] = '.') do
        incr j
      done;
      push Other s !j;
      i := !j
    end
    else begin
      (match c with
      | '.' -> push Dot s (s + 1)
      | ',' -> push Comma s (s + 1)
      | '(' -> push Lparen s (s + 1)
      | ')' -> push Rparen s (s + 1)
      | ';' -> push Semi s (s + 1)
      | _ -> push Other s (s + 1));
      incr i
    end
  done;
  (List.rev !toks, !dead)

let in_dead dead offset =
  List.exists
    (fun d ->
      d.d_start < offset
      && (offset < d.d_stop || ((not d.closed) && offset <= d.d_stop)))
    dead

(* start of the identifier ending at [stop] (exclusive) *)
let word_start text stop =
  let i = ref stop in
  while !i > 0 && is_ident_char text.[!i - 1] do
    decr i
  done;
  !i

(* --- statement scope ------------------------------------------------------ *)

let upper = String.uppercase_ascii
let ieq a b = String.lowercase_ascii a = String.lowercase_ascii b

(* tokens of the statement holding [pos]: between the [;] before it and the
   [;] after it *)
let statement_tokens tokens ~pos =
  let before = List.filter (fun t -> t.stop_ <= pos) tokens in
  let after = List.filter (fun t -> t.stop_ > pos) tokens in
  let rec since_semi acc = function
    | [] -> acc
    | t :: rest -> if t.tok = Semi then acc else since_semi (t :: acc) rest
  in
  let head = since_semi [] (List.rev before) in
  let rec until_semi = function
    | [] -> []
    | t :: rest -> if t.tok = Semi then [] else t :: until_semi rest
  in
  head @ until_semi after

type scoped = {
  s_schema : string option;
  s_name : string;
  s_alias : string option;
}

let name_of = function
  | Word w when not (Sql_keywords.is_reserved w) -> Some w
  | Quoted q -> Some q
  | _ -> None

(* Tables a statement brings into scope: every [FROM] / [JOIN] / [UPDATE] /
   [INTO] target, with its optional schema qualifier and alias
   ([FROM users u], [JOIN auth.users AS au], [FROM a, b x]). Subqueries are
   skipped as targets but their own clauses are still scanned. *)
let scope_of tokens =
  let toks = List.map (fun t -> t.tok) tokens in
  let rec skip_modifiers = function
    | Word w :: rest when List.mem (upper w) [ "ONLY"; "LATERAL" ] ->
        skip_modifiers rest
    | rest -> rest
  in
  let table_ref = function
    | a :: Dot :: b :: rest -> (
        match (name_of a, name_of b) with
        | Some s, Some t -> Some (Some s, t, rest)
        | _ -> None)
    | a :: rest -> Option.map (fun t -> (None, t, rest)) (name_of a)
    | [] -> None
  in
  let alias = function
    | Word w :: a :: rest when upper w = "AS" -> (name_of a, rest)
    | (Word _ as a) :: rest when name_of a <> None -> (name_of a, rest)
    | Quoted q :: rest -> (Some q, rest)
    | rest -> (None, rest)
  in
  let rec targets ~list acc toks =
    match table_ref (skip_modifiers toks) with
    | None -> (acc, toks)
    | Some (s_schema, s_name, rest) -> (
        let s_alias, rest = alias rest in
        let acc = { s_schema; s_name; s_alias } :: acc in
        match rest with
        | Comma :: rest when list -> targets ~list acc rest
        | _ -> (acc, rest))
  in
  let rec go acc = function
    | [] -> List.rev acc
    | Word w :: rest -> (
        match upper w with
        | "FROM" | "UPDATE" ->
            let acc, rest = targets ~list:true acc rest in
            go acc rest
        | "JOIN" | "INTO" ->
            let acc, rest = targets ~list:false acc rest in
            go acc rest
        | _ -> go acc rest)
    | _ :: rest -> go acc rest
  in
  go [] toks

(* --- slot detection ------------------------------------------------------- *)

type slot =
  | Qualified of string list
      (** [q.] or [s.q.]: qualifier words, outer first *)
  | Table_slot  (** a table name goes here *)
  | Open  (** an expression, a column or a keyword *)

let table_intro w =
  List.mem (upper w) [ "FROM"; "JOIN"; "INTO"; "UPDATE"; "TABLE" ]

let clause_starters =
  [
    "SELECT";
    "FROM";
    "WHERE";
    "JOIN";
    "ON";
    "USING";
    "SET";
    "GROUP";
    "ORDER";
    "BY";
    "HAVING";
    "VALUES";
    "INTO";
    "UPDATE";
    "LIMIT";
    "RETURNING";
  ]

(* the clause a [,] belongs to: the nearest clause keyword before it at the
   same parenthesis depth *)
let clause_of_comma rev_before =
  let rec go depth = function
    | [] -> None
    | Rparen :: rest -> go (depth + 1) rest
    | Lparen :: rest -> if depth = 0 then None else go (depth - 1) rest
    | Word w :: _ when depth = 0 && List.mem (upper w) clause_starters ->
        Some (upper w)
    | _ :: rest -> go depth rest
  in
  go 0 rev_before

let ident = function Word w | Quoted w -> Some w | _ -> None

let slot_of rev_before =
  match rev_before with
  | Dot :: q :: rest -> (
      match (ident q, rest) with
      | Some q, Dot :: s :: _ -> (
          match ident s with
          | Some s -> Qualified [ s; q ]
          | None -> Qualified [])
      | Some q, _ -> Qualified [ q ]
      | None, _ -> Qualified [])
  | Dot :: _ -> Qualified []
  | Word w :: _ when table_intro w -> Table_slot
  | Comma :: rest -> (
      match clause_of_comma rest with
      | Some ("FROM" | "UPDATE") -> Table_slot
      | _ -> Open)
  | _ -> Open

(* --- candidates ----------------------------------------------------------- *)

let table_item (t : Sql.table) =
  {
    label = t.name;
    kind = Table;
    detail = Option.map (fun s -> s ^ " schema") t.schema;
  }

let column_items (t : Sql.table) =
  List.map
    (fun (c : Sql.column) ->
      {
        label = c.name;
        kind = Column;
        detail =
          Some
            (match c.data_type with
            | Some d -> t.name ^ "." ^ c.name ^ " : " ^ d
            | None -> t.name);
      })
    t.columns

let dedup items =
  let seen = Hashtbl.create 64 in
  List.filter
    (fun it ->
      let key = (it.kind, it.label) in
      if Hashtbl.mem seen key then false
      else begin
        Hashtbl.add seen key ();
        true
      end)
    items

let schemas_of tables =
  List.filter_map (fun (t : Sql.table) -> t.schema) tables
  |> List.sort_uniq compare

let tables_named ~tables ?schema name =
  List.filter
    (fun (t : Sql.table) ->
      ieq t.name name
      &&
      match (schema, t.schema) with
      | Some s, Some ts -> ieq s ts
      | Some _, None -> false
      | None, _ -> true)
    tables

(* tables a scope entry names in the cache *)
let resolve_scoped ~tables (s : scoped) =
  tables_named ~tables ?schema:s.s_schema s.s_name

let qualified_items ~tables ~scope quals =
  match quals with
  | [ q ] -> (
      match
        List.find_opt
          (fun s -> Option.fold ~none:false ~some:(ieq q) s.s_alias)
          scope
      with
      | Some s -> List.concat_map column_items (resolve_scoped ~tables s)
      | None -> (
          let named =
            match List.find_opt (fun s -> ieq s.s_name q) scope with
            | Some s -> resolve_scoped ~tables s
            | None -> tables_named ~tables q
          in
          match named with
          | _ :: _ -> List.concat_map column_items named
          | [] ->
              (* a schema qualifier lists that schema's tables *)
              List.filter
                (fun (t : Sql.table) ->
                  Option.fold ~none:false ~some:(ieq q) t.schema)
                tables
              |> List.map table_item))
  | [ s; t ] -> List.concat_map column_items (tables_named ~tables ~schema:s t)
  | _ -> []

let vocabulary dialect =
  let kws = Sql_keywords.keywords dialect in
  List.map (fun k -> { label = k; kind = Keyword; detail = None }) kws
  @ (Sql_keywords.functions dialect
    |> List.filter (fun f -> not (List.mem f kws))
    |> List.map (fun f ->
        { label = f; kind = Function; detail = Some "function" }))

(** Candidates at byte [offset] of the SQL [text] (a db block body):
    - inside a string literal, a comment or a [{{ref}}] — nothing;
    - after [q.] — the columns of the table aliased or named [q] in the
      statement (or of table [q] in the schema cache), or the tables of schema
      [q]; after [s.t.] — the columns of [s.t]; never keywords;
    - after FROM / JOIN / INTO / UPDATE / TABLE (or a comma in a FROM list) —
      every table, the schemas when there are several, plus keywords and
      functions;
    - anywhere else — the columns of the tables the statement brings into scope
      (every table's columns and names when none resolve), plus keywords and
      functions.

    Scope is per statement: tables named in other [;]-separated statements of
    the block do not leak in. *)
let complete ?(dialect = Sql.Generic) ~(tables : Sql.table list) ~text ~offset
    () =
  let offset = max 0 (min offset (String.length text)) in
  let tokens, dead = lex ~dialect text in
  if in_dead dead offset then []
  else
    let ws = word_start text offset in
    let stmt = statement_tokens tokens ~pos:ws in
    let scope = scope_of stmt in
    let rev_before =
      List.filter (fun t -> t.stop_ <= ws) stmt |> List.rev_map (fun t -> t.tok)
    in
    let items =
      match slot_of rev_before with
      | Qualified quals -> qualified_items ~tables ~scope quals
      | Table_slot ->
          let schemas = schemas_of tables in
          List.map table_item tables
          @ (if List.length schemas > 1 then
               List.map
                 (fun s -> { label = s; kind = Schema; detail = Some "schema" })
                 schemas
             else [])
          @ vocabulary dialect
      | Open ->
          let in_scope = List.concat_map (resolve_scoped ~tables) scope in
          (if in_scope <> [] then List.concat_map column_items in_scope
           else List.concat_map column_items tables @ List.map table_item tables)
          @ vocabulary dialect
    in
    dedup items
