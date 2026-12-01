(* JSON values from a block's last successful response, supplied by the
   caller as pure data (the IO shell parses storage JSON into this ADT).
   Navigation is STRICT — it mirrors the runtime resolver exactly, so a
   [None] here simply means "no value preview", never a diagnostic. *)

type t =
  | Null
  | Bool of bool
  | Number of string  (** verbatim literal — no float round-trip *)
  | String of string
  | Array_ of t list
  | Object_ of (string * t) list

let is_index seg =
  seg <> "" && String.for_all (fun c -> c >= '0' && c <= '9') seg

(* db view at the response level: results/messages/stats pass through,
   a numeric segment indexes [results], a bare key reads the first
   result's first row *)
let db_view_get fields seg =
  let results =
    match List.assoc_opt "results" fields with
    | Some (Array_ rs) -> rs
    | _ -> []
  in
  if List.mem seg [ "results"; "messages"; "stats" ] then
    List.assoc_opt seg fields
  else if is_index seg then List.nth_opt results (int_of_string seg)
  else
    match results with
    | Object_ first :: _ -> (
        match List.assoc_opt "rows" first with
        | Some (Array_ (Object_ row :: _)) -> List.assoc_opt seg row
        | _ -> None)
    | _ -> None

let rec nav value ~db_view i = function
  | [] -> Some value
  | seg :: rest -> (
      match value with
      | Object_ fields when db_view -> (
          match db_view_get fields seg with
          | Some next -> nav next ~db_view:false (i + 1) rest
          | None -> None)
      | Object_ fields -> (
          match List.assoc_opt seg fields with
          | Some next -> nav next ~db_view:false (i + 1) rest
          | None -> None)
      | Array_ items when is_index seg -> (
          match List.nth_opt items (int_of_string seg) with
          | Some next -> nav next ~db_view:false (i + 1) rest
          | None -> None)
      | _ -> None)

let resolve_ref ~response ~status ~db segments =
  match segments with
  | "response" :: rest -> nav response ~db_view:db 0 rest
  | [ "status" ] -> Some (String status)
  | _ -> None

let resolve_prev ~response ~db segments = nav response ~db_view:db 0 segments

(* direct navigation (shell results): a leading [response] segment is
   skipped unless the result itself has such a field *)
let resolve_direct ~response segments =
  match (segments, response) with
  | "response" :: rest, Object_ fields
    when not (List.mem_assoc "response" fields) ->
      nav response ~db_view:false 0 rest
  | "response" :: rest, (Null | Bool _ | Number _ | String _ | Array_ _) ->
      nav response ~db_view:false 0 rest
  | _ -> nav response ~db_view:false 0 segments

(* JSON-style string literal: escapes the quote, the backslash and control
   characters, and keeps UTF-8 text as is ([%S] would print it as octal
   byte escapes) *)
let quote s =
  let buf = Buffer.create (String.length s + 2) in
  Buffer.add_char buf '"';
  String.iter
    (function
      | '"' -> Buffer.add_string buf "\\\""
      | '\\' -> Buffer.add_string buf "\\\\"
      | '\n' -> Buffer.add_string buf "\\n"
      | '\r' -> Buffer.add_string buf "\\r"
      | '\t' -> Buffer.add_string buf "\\t"
      | c when Char.code c < 0x20 ->
          Buffer.add_string buf (Printf.sprintf "\\u%04x" (Char.code c))
      | c -> Buffer.add_char buf c)
    s;
  Buffer.add_char buf '"';
  Buffer.contents buf

(* longest prefix of [s] of at most [n] bytes that does not split a UTF-8
   sequence *)
let utf8_prefix s n =
  if String.length s <= n then s
  else
    let rec back i =
      if i > 0 && Char.code s.[i] land 0xC0 = 0x80 then back (i - 1) else i
    in
    String.sub s 0 (back n)

(* compact single-line rendering, truncated for hover use *)
let preview ?(max_len = 120) value =
  let buf = Buffer.create 64 in
  let full = ref true in
  let add s = if Buffer.length buf <= max_len then Buffer.add_string buf s in
  let rec go = function
    | Null -> add "null"
    | Bool b -> add (string_of_bool b)
    | Number n -> add n
    | String s -> add (quote s)
    | Array_ items ->
        add "[";
        List.iteri
          (fun i v ->
            if i > 0 then add ", ";
            go v)
          items;
        add "]"
    | Object_ fields ->
        add "{";
        List.iteri
          (fun i (k, v) ->
            if i > 0 then add ", ";
            add (k ^ ": ");
            go v)
          fields;
        add "}"
  in
  go value;
  if Buffer.length buf > max_len then full := false;
  let s = Buffer.contents buf in
  if !full then s else utf8_prefix s max_len ^ "…"

(* One short word for a completion detail, like the desktop popup shows:
   a scalar as itself (a string cut to [max_chars] characters), a
   container by its size. *)
let hint ?(max_chars = 40) = function
  | Null -> "null"
  | Bool b -> string_of_bool b
  | Number n -> n
  | String s -> (
      (* byte offset of the character after the first [n], when [s] has
         more than [n] characters *)
      let rec offset_after i n =
        if i >= String.length s then None
        else if Char.code s.[i] land 0xC0 = 0x80 then offset_after (i + 1) n
        else if n = 0 then Some i
        else offset_after (i + 1) (n - 1)
      in
      match (offset_after 0 max_chars, offset_after 0 (max_chars - 1)) with
      | Some _, Some cut -> quote (String.sub s 0 cut ^ "…")
      | _ -> quote s)
  | Array_ items -> Printf.sprintf "Array(%d)" (List.length items)
  | Object_ [ _ ] -> "{1 key}"
  | Object_ fields -> Printf.sprintf "{%d keys}" (List.length fields)
