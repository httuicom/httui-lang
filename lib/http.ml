(* Extracts highlightable HTTP tokens from a ```http block's content via
   the tree-sitter CST. Offsets are doc-absolute (content offsets shifted
   by the block's position). Subtrees carrying ERROR/MISSING are skipped:
   a half-typed request line must not produce misleading tokens. *)

type kind =
  | Method
  | Header_name
  | Header_value
  | Query_key  (** key of a [?k=v] / [&k=v] continuation line *)
  | Query_value
  | Punctuation  (** the [?], [&] and [=] of a query line; JSON structure *)
  | Comment  (** any [#] line: comments, descriptions, disabled rows *)
  | Json_key
  | Json_string
  | Json_number
  | Json_literal  (** [true], [false], [null] *)

type token = { start_ : int; stop_ : int; kind : kind }

let named_children node =
  let rec go i acc =
    if i < 0 then acc
    else
      match Tree_sitter.Node.child node i with
      | Some c when Tree_sitter.Node.is_named c -> go (i - 1) (c :: acc)
      | _ -> go (i - 1) acc
  in
  go (Tree_sitter.Node.child_count node - 1) []

let token_of node ~base ~kind =
  {
    start_ = base + Tree_sitter.Node.start_byte node;
    stop_ = base + Tree_sitter.Node.end_byte node;
    kind;
  }

(* [?a=1&b=2] at doc-absolute [start_]: the leading [?]/[&] and every
   separator are punctuation, then each pair splits into key, [=], value *)
let query_tokens line ~start_ =
  let tok s e kind = { start_ = start_ + s; stop_ = start_ + e; kind } in
  let n = String.length line in
  let pair s e =
    if e <= s then []
    else
      match String.index_from_opt line s '=' with
      | Some eq when eq < e ->
          (if eq > s then [ tok s eq Query_key ] else [])
          @ [ tok eq (eq + 1) Punctuation ]
          @ if e > eq + 1 then [ tok (eq + 1) e Query_value ] else []
      | _ -> [ tok s e Query_key ]
  in
  let rec pairs s =
    if s >= n then []
    else
      match String.index_from_opt line s '&' with
      | Some amp ->
          pair s amp @ (tok amp (amp + 1) Punctuation :: pairs (amp + 1))
      | None -> pair s n
  in
  if n = 0 then [] else tok 0 1 Punctuation :: pairs 1

let json_kind = function
  | Json_lex.Key -> Json_key
  | Json_lex.String_ -> Json_string
  | Json_lex.Number -> Json_number
  | Json_lex.Literal -> Json_literal
  | Json_lex.Punctuation -> Punctuation

let rec collect node ~content ~base acc =
  let open Tree_sitter.Node in
  if is_error node || has_error node then
    (* descend anyway: an ERROR inside one line must not silence the
       rest of the block *)
    List.fold_left
      (fun acc c -> collect c ~content ~base acc)
      acc (named_children node)
  else
    let text () =
      String.sub content (start_byte node) (end_byte node - start_byte node)
    in
    match kind node with
    | "comment_line" | "desc_line" | "disabled_query_line"
    | "disabled_header_line" ->
        token_of node ~base ~kind:Comment :: acc
    | "query_line" ->
        List.rev_append
          (query_tokens (text ()) ~start_:(base + start_byte node))
          acc
    | "body" ->
        let body = text () in
        if Json_lex.looks_like_json body then
          List.rev_append
            (Json_lex.tokens ~base:(base + start_byte node) body
            |> List.map (fun (t : Json_lex.token) ->
                { start_ = t.start_; stop_ = t.stop_; kind = json_kind t.kind })
            )
            acc
        else acc
    | "request_line" ->
        List.fold_left
          (fun acc c ->
            if kind c = "method" then token_of c ~base ~kind:Method :: acc
            else acc)
          acc (named_children node)
    | "header_line" ->
        List.fold_left
          (fun acc c ->
            match kind c with
            | "header_name" -> token_of c ~base ~kind:Header_name :: acc
            | "header_value" -> token_of c ~base ~kind:Header_value :: acc
            | _ -> acc)
          acc (named_children node)
    | _ ->
        List.fold_left
          (fun acc c -> collect c ~content ~base acc)
          acc (named_children node)

let of_block (b : Block.t) =
  if b.lang <> "http" || String.length b.content = 0 then []
  else
    let tree = Http_grammar.parse b.content in
    let root = Tree_sitter.Tree.root_node tree in
    List.rev (collect root ~content:b.content ~base:b.content_offset [])
