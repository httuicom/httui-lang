(* A fenced executable block as pure data. This record is the contract
   between block discovery (fence scanner today, possibly a markdown CST
   in the future) and every analysis: producers may change, the analysis
   never learns where blocks came from. *)

type t = {
  lang : string;  (** info-string language token ("http", "db-postgres") *)
  lang_offset : int;
      (** byte offset (doc-absolute) of the lang token; meaningful only when
          [lang] is non-empty *)
  alias : string option;  (** [alias=...] from the info string *)
  alias_offset : int option;
      (** byte offset (doc-absolute) of the alias value, when present *)
  info : (string * string) list;
      (** every [key=value] info-string token after the lang, in order *)
  info_tokens : (int * int) list;
      (** doc-absolute spans of each [key=value] info-string token after the
          lang *)
  content : string;  (** fence body, without the fence lines *)
  content_offset : int;  (** byte offset (doc-absolute) of [content] *)
  open_line : int;  (** 0-based line of the opening fence *)
}

let starts_with ~prefix s =
  String.length s >= String.length prefix
  && String.sub s 0 (String.length prefix) = prefix

(** the db family: a bare [db] fence (generic dialect) or [db-<dialect>] *)
let is_db_lang lang = lang = "db" || starts_with ~prefix:"db-" lang

let is_shell_lang lang = lang = "shell"
let is_db t = is_db_lang t.lang
let is_shell t = is_shell_lang t.lang

let is_executable t =
  t.lang = "http" || is_db_lang t.lang || is_shell_lang t.lang

let info_value t key = List.assoc_opt key t.info
let known_dialect_suffixes = [ "postgres"; "mysql"; "sqlite" ]

(** Connection a db block runs against: the [connection=] info token (a
    connection name, the key of the app's schema cache). The legacy
    [connection_id=] token and a legacy [db-<connection>] fence whose suffix is
    not a dialect keep working as fallbacks. [None] for non-db blocks and db
    blocks without a connection. *)
let connection_id t =
  if not (is_db t) then None
  else
    match (info_value t "connection", info_value t "connection_id") with
    | Some c, _ when c <> "" -> Some c
    | _, Some c when c <> "" -> Some c
    | _ ->
        if starts_with ~prefix:"db-" t.lang then
          let suffix = String.sub t.lang 3 (String.length t.lang - 3) in
          if suffix = "" || List.mem suffix known_dialect_suffixes then None
          else Some suffix
        else None
