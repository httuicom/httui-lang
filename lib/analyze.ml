(* Reference analysis over a list of blocks: scope, diagnostics, hover
   and completion. Blocks can only reference aliases declared in blocks
   ABOVE them in the document (DAG by construction). A bare [{{KEY}}]
   (no dot path) may be an environment variable: it is flagged only when
   the caller supplies the active environment's keys and it is neither one
   of them nor an alias in scope — with no active environment there is
   nothing to check it against.

   [shapes] maps an alias to the inferred shape of its last successful
   response (supplied by the caller; this layer never performs IO).
   Field-level findings are warnings: the shape is an inference from the
   last run, not ground truth.

   A ref may name another note of the vault
   ([{{notes/api/auth.md/login.response.body}}]): it reaches any aliased block
   of that note — the above-only rule is per note — through the [notes]
   lookup the caller supplies; without one (no known vault) such refs stay
   unchecked. *)

type severity = Error | Warning

type diagnostic = {
  start_ : int;  (** doc-absolute byte range *)
  stop_ : int;
  message : string;
  severity : severity;
}

type hover = { h_start : int; h_stop : int; markdown : string }

type note = {
  note_blocks : Block.t list;
  note_shapes : (string * Shape.t) list;
  note_values : (string * (Json_value.t * string)) list;
}
(** Another note of the vault, as the caller read it: its blocks and the stored
    results of its aliases (the same data the current note's refs get). *)

type entry_kind = Folder_entry | Note_entry

type notes = {
  self : string;  (** this note's vault-relative path *)
  lookup : string -> note option;
      (** the note at a vault-relative path; [None] when there is none *)
  entries : string -> (string * entry_kind) list;
      (** children of a vault-relative folder ([""] is the root) that lead to
          notes *)
}

(** aliases declared by executable blocks strictly before index [i] — the
    runtime only collects executable blocks, so an alias on any other fence
    cannot be referenced *)
let aliases_above blocks ~index =
  List.filteri (fun j _ -> j < index) blocks
  |> List.filter_map (fun (b : Block.t) ->
      match b.alias with
      | Some a when Block.is_executable b -> Some (a, b)
      | _ -> None)

let prev_name = "$prev"

(* mirror of the runtime [$prev]: the closest block above that the
   collector surfaces — executable AND aliased *)
let prev_decl blocks ~index =
  List.filteri (fun j _ -> j < index) blocks
  |> List.filter (fun (b : Block.t) -> Block.is_executable b && b.alias <> None)
  |> List.rev
  |> function
  | [] -> None
  | b :: _ -> Some b

(* the declaring block of a ref head: the previous executable block for
   [$prev], the aliased block in scope otherwise *)
let decl_of ~blocks ~index ~scope name =
  if name = prev_name then prev_decl blocks ~index
  else List.assoc_opt name scope

type typed_ctx = {
  resolve : string list -> Shape.resolution;
  level : string list -> Shape.level option;
  value : string list -> Json_value.t option;
      (** value at the path in the last response, when the caller supplied one
          ([values] maps alias -> (response, status)) *)
}

(* Resolvers for a ref head against [shape]. Shell results are navigated
   directly ([{{hi.stdout}}]); named http/db refs navigate the
   {response, status} envelope; [$prev] roots at the previous response. *)
let ctx_of_shape ~(decl : Block.t) ~is_prev ~value_src shape =
  let db = Block.is_db decl in
  if Block.is_shell decl then
    {
      resolve = Shape.resolve_direct ~response:shape;
      level = Shape.level_at_direct ~response:shape;
      value =
        (fun segs ->
          Option.bind value_src (fun (response, _status) ->
              Json_value.resolve_direct ~response segs));
    }
  else if is_prev then
    {
      resolve = Shape.resolve_prev ~response:shape ~db;
      level = Shape.level_at_prev ~response:shape ~db;
      value =
        (fun segs ->
          Option.bind value_src (fun (response, _status) ->
              Json_value.resolve_prev ~response ~db segs));
    }
  else
    {
      resolve = Shape.resolve_ref ~response:shape ~db;
      level = Shape.level_at ~response:shape ~db;
      value =
        (fun segs ->
          Option.bind value_src (fun (response, status) ->
              Json_value.resolve_ref ~response ~status ~db segs));
    }

(* typed resolvers for a ref head, when its declaration has an inferred
   shape — the stored one, else one inferred from the stored value; [None]
   keeps the ref untyped (no field-level findings) *)
let typed_ctx_of ~shapes ~values ~is_prev (decl : Block.t) key =
  let value_src = Option.bind key (fun a -> List.assoc_opt a values) in
  let shape =
    match Option.bind key (fun a -> List.assoc_opt a shapes) with
    | Some shape -> Some shape
    | None -> Option.map (fun (v, _status) -> Shape.of_value v) value_src
  in
  Option.map (ctx_of_shape ~decl ~is_prev ~value_src) shape

let typed_ctx ~shapes ~values ~blocks ~index ~scope name =
  match decl_of ~blocks ~index ~scope name with
  | None -> None
  | Some (decl : Block.t) ->
      let key = if name = prev_name then decl.alias else Some name in
      typed_ctx_of ~shapes ~values ~is_prev:(name = prev_name) decl key

(* --- refs to another note ------------------------------------------------ *)

(** the block declaring [alias] among another note's blocks: any aliased
    executable block, wherever it sits in that note *)
let decl_in_note blocks alias =
  List.find_opt
    (fun (b : Block.t) -> Block.is_executable b && b.alias = Some alias)
    blocks

let same_note a b = Vault_path.canonical a = Vault_path.canonical b

type cross =
  | Unchecked  (** no vault to check against *)
  | Self  (** the note path is this note's own *)
  | No_note
  | No_alias
  | Found_in of note * Block.t

let resolve_cross ~notes (n : Refs.note_ref) alias =
  match notes with
  | None -> Unchecked
  | Some ns when same_note n.note_path ns.self -> Self
  | Some ns -> (
      match ns.lookup n.note_path with
      | None -> No_note
      | Some note -> (
          match decl_in_note note.note_blocks alias with
          | None -> No_alias
          | Some decl -> Found_in (note, decl)))

let cross_ctx note decl alias =
  typed_ctx_of ~shapes:note.note_shapes ~values:note.note_values ~is_prev:false
    decl (Some alias)

(* how messages name a ref's head: its alias, behind the note path when it
   names another note *)
let ref_head (r : Refs.occurrence) =
  match r.note with Some n -> n.note_path ^ "/" ^ r.name | None -> r.name

(* typed resolvers for any ref: a local head or a block of another note *)
let ref_ctx ~notes ~shapes ~values ~blocks ~index ~scope (r : Refs.occurrence) =
  match r.note with
  | None -> typed_ctx ~shapes ~values ~blocks ~index ~scope r.name
  | Some n -> (
      match resolve_cross ~notes n r.name with
      | Found_in (note, decl) -> cross_ctx note decl r.name
      | _ -> None)

(* path segment texts paired with their doc-absolute ranges *)
let segments_of (b : Block.t) (r : Refs.occurrence) =
  List.map
    (fun (s, e) ->
      (String.sub b.content (s - b.content_offset) (e - s), (s, e)))
    r.path_segments

(* Fields a response has, for the [response]-less check when no shape is
   stored: the http result the executors write, and the db one. *)
let http_response_fields =
  [
    "body";
    "status";
    "status_code";
    "status_text";
    "headers";
    "cookies";
    "size_bytes";
    "elapsed_ms";
    "timing";
  ]

let db_response_fields = [ "results"; "messages"; "stats"; "plan" ]

(* The canonical ref form is [{{alias.response.<path>}}]: a named http/db ref
   navigates a {response, status} envelope. [Some fixed] (the corrected ref
   body) when the path skips [response] and would resolve under it —
   against the inferred shape when there is one, else when its first
   segment is a field responses have. Shell refs and [$prev] root at the
   result itself, so they never miss it. The envelope's own [status] stays
   valid only when the response has no field of that name. *)
let missing_response_of ~(decl : Block.t) ~ctx (r : Refs.occurrence) segs =
  match segs with
  | first :: _
    when first <> "response" && r.name <> prev_name && not (Block.is_shell decl)
    ->
      let resolves =
        match ctx () with
        | Some ctx -> (
            match ctx.resolve ("response" :: segs) with
            | Shape.Found _ -> true
            | _ -> false)
        | None ->
            List.mem first
              (if Block.is_db decl then db_response_fields
               else http_response_fields)
      in
      let n = String.length r.name in
      if resolves then
        Some
          (ref_head r ^ ".response"
          ^ String.sub r.local_text n (String.length r.local_text - n))
      else None
  | _ -> None

let missing_response ~shapes ~values ~blocks ~index ~scope (r : Refs.occurrence)
    segs =
  match decl_of ~blocks ~index ~scope r.name with
  | Some decl ->
      missing_response_of ~decl
        ~ctx:(fun () -> typed_ctx ~shapes ~values ~blocks ~index ~scope r.name)
        r segs
  | None -> None

let path_until segs ~index name =
  String.concat "."
    (name :: (List.filteri (fun j _ -> j < index) segs |> List.map fst))

let field_diagnostic ~resolve (r : Refs.occurrence) segs =
  match (resolve (List.map fst segs) : Shape.resolution) with
  | Found _ | Opaque -> None
  | Missing { index; segment; available } ->
      let start_, stop_ = snd (List.nth segs index) in
      let hint =
        match Shape.suggest segment available with
        | Some s -> Printf.sprintf " — did you mean '%s'?" s
        | None -> ""
      in
      Some
        {
          start_;
          stop_;
          message =
            Printf.sprintf
              "Field '%s' not found in '%s' (inferred from the last run)%s"
              segment
              (path_until segs ~index (ref_head r))
              hint;
          severity = Warning;
        }
  | Not_object { index; segment; parent } ->
      let start_, stop_ = snd (List.nth segs index) in
      Some
        {
          start_;
          stop_;
          message =
            Printf.sprintf "Cannot access '%s' — '%s' is a %s, not an object"
              segment
              (path_until segs ~index (ref_head r))
              parent;
          severity = Warning;
        }

(* --- cross-language ref-vs-column type check (db-* blocks) --------------- *)

let comparison_ops = [ "="; "<>"; "!="; "<="; ">="; "<"; ">" ]

(* Text strictly between byte offsets [a] and [b] of [text], trimmed. *)
let between text a b =
  if b <= a || a < 0 || b > String.length text then ""
  else String.trim (String.sub text a (b - a))

(* The data type of [col] across [tables]: the unique type when the column
   name appears with a single category, else [None] (ambiguous columns are
   skipped — leniency). *)
let column_category tables col =
  let col = String.lowercase_ascii col in
  let cats =
    List.concat_map
      (fun (t : Sql.table) ->
        List.filter_map
          (fun (c : Sql.column) ->
            if String.lowercase_ascii c.name = col then
              Option.map Sql_types.of_column c.data_type
            else None)
          t.columns)
      tables
    |> List.sort_uniq compare
  in
  match cats with [ c ] -> Some c | _ -> None

(* For db block [b], pair each ref compared to a column (`col OP {{ref}}`
   or `{{ref}} OP col`) and warn when their type categories are
   incompatible. [resolve_type] turns a ref occurrence into its inferred
   category (via the shape cache); [tables] is the connection's schema.
   Text is read from the block content; ranges stay doc-absolute. *)
let sql_ref_diagnostics ~tables ~resolve_type (b : Block.t) =
  let base = b.content_offset in
  let gap a z = between b.content (a - base) (z - base) in
  let fields =
    Sql.walk b.content
    |> List.filter_map (fun (n : Sql.node) ->
        if n.kind = "field" then
          Some
            ( String.sub b.content n.start_ (n.stop_ - n.start_),
              base + n.start_,
              base + n.stop_ )
        else None)
  in
  Refs.of_block b
  |> List.filter_map (fun (r : Refs.occurrence) ->
      (* a column whose comparison operator sits in the gap to the ref,
         on either side *)
      let paired =
        List.find_map
          (fun (name, fs, fe) ->
            if fe <= r.ref_start && List.mem (gap fe r.ref_start) comparison_ops
            then Some name
            else if
              r.ref_stop <= fs && List.mem (gap r.ref_stop fs) comparison_ops
            then Some name
            else None)
          fields
      in
      match paired with
      | None -> None
      | Some col -> (
          match (column_category tables col, resolve_type r) with
          | Some cat, Some ref_cat when not (Sql_types.compatible cat ref_cat)
            ->
              Some
                {
                  start_ = r.name_start;
                  stop_ = r.ref_stop;
                  message =
                    Printf.sprintf
                      "Type mismatch: column '%s' is %s but {{%s}} is %s" col
                      (Sql_types.to_string cat) r.name
                      (Sql_types.to_string ref_cat);
                  severity = Warning;
                }
          | _ -> None))

(* a bare [{{KEY}}] that resolves nowhere: there is an active environment
   ([env_keys] non-empty), and KEY is neither one of its variables nor an
   alias in scope *)
let unknown_variable ~env_keys ~scope (r : Refs.occurrence) =
  r.note = None && (not r.has_path) && r.name <> prev_name && env_keys <> []
  && (not (List.mem_assoc r.name env_keys))
  && not (List.mem_assoc r.name scope)

(* A ref naming another note: the note must exist and not be this one, and
   declare the alias; then the same envelope and field rules as a local
   ref, against that note's stored results. A block with no stored result
   yet is fine — the runtime runs it first. *)
let cross_diagnostic ~notes (n : Refs.note_ref) (r : Refs.occurrence) segs =
  let at start_ stop_ message =
    Some { start_; stop_; message; severity = Error }
  in
  match resolve_cross ~notes n r.name with
  | Unchecked -> None
  | Self ->
      at n.note_start n.note_stop
        (Printf.sprintf "'%s' points to this note — write {{%s}}" n.note_path
           r.local_text)
  | No_note ->
      at n.note_start n.note_stop
        (Printf.sprintf "Unknown note '%s' — no such note in the vault"
           n.note_path)
  | No_alias ->
      at r.name_start r.name_stop
        (Printf.sprintf "Unknown block alias '%s' — %s declares no alias=%s"
           r.name n.note_path r.name)
  | Found_in (note, decl) -> (
      let ctx () = cross_ctx note decl r.name in
      match missing_response_of ~decl ~ctx r (List.map fst segs) with
      | Some fixed ->
          let start_, stop_ = snd (List.hd segs) in
          at start_ stop_
            (Printf.sprintf "Missing `response`: use {{%s}}" fixed)
      | None ->
          Option.bind (ctx ()) (fun ctx ->
              field_diagnostic ~resolve:ctx.resolve r segs))

let diagnostics ?(shapes = []) ?(values = []) ?(env_keys = []) ?notes
    ?(sql_tables_for = fun _ -> []) blocks =
  List.concat
    (List.mapi
       (fun i (b : Block.t) ->
         if not (Block.is_executable b) then []
         else
           let scope = aliases_above blocks ~index:i in
           let ref_diags =
             Refs.of_block b
             |> List.filter_map (fun (r : Refs.occurrence) ->
                 let typo_check () =
                   Option.bind
                     (typed_ctx ~shapes ~values ~blocks ~index:i ~scope r.name)
                     (fun ctx ->
                       field_diagnostic ~resolve:ctx.resolve r (segments_of b r))
                 in
                 if r.note <> None then
                   Option.bind r.note (fun n ->
                       cross_diagnostic ~notes n r (segments_of b r))
                 else if r.name = prev_name then
                   if prev_decl blocks ~index:i = None then
                     Some
                       {
                         start_ = r.name_start;
                         stop_ = r.name_stop;
                         message =
                           "No previous block to reference with {{$prev}}";
                         severity = Error;
                       }
                   else typo_check ()
                 else if unknown_variable ~env_keys ~scope r then
                   Some
                     {
                       start_ = r.name_start;
                       stop_ = r.name_stop;
                       message =
                         Printf.sprintf
                           "Unknown variable '%s' — not in the active \
                            environment and no block above declares alias=%s"
                           r.name r.name;
                       severity = Warning;
                     }
                 else if not r.has_path then None
                 else if not (List.mem_assoc r.name scope) then
                   Some
                     {
                       start_ = r.name_start;
                       stop_ = r.name_stop;
                       message =
                         Printf.sprintf
                           "Unknown block alias '%s' — no block above declares \
                            alias=%s"
                           r.name r.name;
                       severity = Error;
                     }
                 else
                   let segs = segments_of b r in
                   match
                     missing_response ~shapes ~values ~blocks ~index:i ~scope r
                       (List.map fst segs)
                   with
                   | Some fixed ->
                       let start_, stop_ = snd (List.hd segs) in
                       Some
                         {
                           start_;
                           stop_;
                           message =
                             Printf.sprintf "Missing `response`: use {{%s}}"
                               fixed;
                           severity = Warning;
                         }
                   | None -> typo_check ())
           in
           let sql_diags =
             match Block.connection_id b with
             | None -> []
             | Some connection_id ->
                 let resolve_type (r : Refs.occurrence) =
                   Option.bind
                     (ref_ctx ~notes ~shapes ~values ~blocks ~index:i ~scope r)
                     (fun ctx ->
                       match ctx.resolve (List.map fst (segments_of b r)) with
                       | Found shape ->
                           Some
                             (Sql_types.of_shape_type (Shape.type_name shape))
                       | _ -> None)
                 in
                 sql_ref_diagnostics
                   ~tables:(sql_tables_for connection_id)
                   ~resolve_type b
           in
           ref_diags @ sql_diags)
       blocks)

let block_index_at blocks ~offset =
  let rec go i = function
    | [] -> None
    | (b : Block.t) :: rest ->
        if
          offset >= b.content_offset
          && offset <= b.content_offset + String.length b.content
        then Some (i, b)
        else go (i + 1) rest
  in
  go 0 blocks

(* refs only resolve inside executable blocks; any other fence is prose *)
let executable_block_at blocks ~offset =
  match block_index_at blocks ~offset with
  | Some (_, b) as found when Block.is_executable b -> found
  | _ -> None

(* The prose line under [offset] as a pseudo block, with the index its refs
   resolve from (the blocks above it); [None] inside any fence — a
   non-executable fence included — or on a fence line. *)
let prose_at doc blocks ~offset =
  if
    offset < 0
    || offset > String.length doc
    || block_index_at blocks ~offset <> None
  then None
  else
    let start = Doc_position.line_start_before doc offset in
    let stop =
      match String.index_from_opt doc start '\n' with
      | Some e -> e
      | None -> String.length doc
    in
    let line = String.sub doc start (stop - start) in
    if Fence_scanner.fence_prefix line <> None then None
    else
      let index =
        List.length
          (List.filter (fun (b : Block.t) -> b.content_offset <= offset) blocks)
      in
      Some
        ( index,
          {
            Block.lang = "";
            lang_offset = start;
            alias = None;
            alias_offset = None;
            info = [];
            info_tokens = [];
            content = line;
            content_offset = start;
            open_line = 0;
          } )

(* --- alias navigation (definition / references / rename) ---------------- *)

type alias_symbol = {
  alias : string;
  decl_range : (int * int) option;
      (** doc-absolute range of the alias value in the declaring block's info
          string, when one is in scope *)
  ref_ranges : (int * int) list;
      (** doc-absolute name-token range of every [{{alias...}}] that resolves to
          that same declaration *)
}

(* The block that declares [name] as seen from block [index]: the nearest
   aliased block strictly above. For [$prev] it is the nearest executable
   aliased block (mirrors the runtime). Returns its index. *)
let decl_index_for blocks ~index name =
  let arr = Array.of_list blocks in
  let rec back j =
    if j < 0 then None
    else
      let (b : Block.t) = arr.(j) in
      let matches =
        Block.is_executable b
        && if name = prev_name then b.alias <> None else b.alias = Some name
      in
      if matches then Some j else back (j - 1)
  in
  back (index - 1)

(* refs to blocks of this note; a ref naming another note never takes part
   in this note's navigation *)
let local_refs b =
  List.filter (fun (r : Refs.occurrence) -> r.note = None) (Refs.of_block b)

(* Every ref the runtime would resolve, with the index it resolves from
   (refs see the blocks strictly before it): refs in executable blocks
   (their block's index) and, given [doc], refs on prose lines (the count of
   blocks above). Refs inside non-executable fences or on fence lines are
   never analyzed. *)
let ref_sites ?doc blocks =
  let in_blocks =
    List.concat
      (List.mapi
         (fun i (b : Block.t) ->
           if Block.is_executable b then
             List.map (fun r -> (i, r)) (local_refs b)
           else [])
         blocks)
  in
  let in_prose =
    match doc with
    | None -> []
    | Some doc ->
        let n = String.length doc in
        let rec lines start acc =
          if start > n then List.rev acc
          else
            let eol =
              match String.index_from_opt doc start '\n' with
              | Some e -> e
              | None -> n
            in
            let has_ref =
              let rec scan k =
                k + 1 < eol
                && ((doc.[k] = '{' && doc.[k + 1] = '{') || scan (k + 1))
              in
              scan start
            in
            let acc =
              if not has_ref then acc
              else
                match prose_at doc blocks ~offset:start with
                | None -> acc
                | Some (index, line) ->
                    List.rev_append
                      (List.map (fun r -> (index, r)) (local_refs line))
                      acc
            in
            lines (eol + 1) acc
        in
        lines 0 []
  in
  in_blocks @ in_prose

(* Resolve the alias symbol under [offset]: the cursor may sit on the
   alias value in a fence info string (a declaration) or on the name
   token of a [{{alias...}}] reference — in an executable block or, given
   [doc], in prose. Path segments are not alias tokens, so they yield
   [None] — rename never touches text that merely looks like an alias. *)
let symbol_at ?doc blocks ~offset =
  let arr = Array.of_list blocks in
  let on_decl =
    let n = Array.length arr in
    let rec find i =
      if i >= n then None
      else
        let (b : Block.t) = arr.(i) in
        match (b.alias, b.alias_offset) with
        | Some a, Some ao
          when Block.is_executable b && offset >= ao
               && offset <= ao + String.length a ->
            Some (i, a)
        | _ -> find (i + 1)
    in
    find 0
  in
  let found =
    match on_decl with
    | Some (i, a) -> Some (i, a)
    | None -> (
        let target =
          match executable_block_at blocks ~offset with
          | Some _ as found -> found
          | None -> Option.bind doc (fun doc -> prose_at doc blocks ~offset)
        in
        match target with
        | None -> None
        | Some (i, b) ->
            local_refs b
            |> List.find_opt (fun (r : Refs.occurrence) ->
                offset >= r.name_start && offset <= r.name_stop)
            |> Option.map (fun (r : Refs.occurrence) -> (i, r.name)))
  in
  match found with
  | None -> None
  | Some (index, alias) ->
      let decl_idx =
        if on_decl <> None then Some index
        else decl_index_for blocks ~index alias
      in
      let decl_range =
        Option.bind decl_idx (fun d ->
            let (b : Block.t) = arr.(d) in
            match (b.alias, b.alias_offset) with
            | Some a, Some ao -> Some (ao, ao + String.length a)
            | _ -> None)
      in
      let ref_ranges =
        match decl_idx with
        | None -> []
        | Some d ->
            ref_sites ?doc blocks
            |> List.filter_map (fun (j, (r : Refs.occurrence)) ->
                if
                  r.name = alias
                  && decl_index_for blocks ~index:j r.name = Some d
                then Some (r.name_start, r.name_stop)
                else None)
            |> List.sort compare
      in
      Some { alias; decl_range; ref_ranges }

(** [(note_path, alias)] of the ref naming another note under [offset] — on its
    note path or its alias — in an executable block or, given [doc], in prose *)
let cross_ref_at ?doc blocks ~offset =
  let target =
    match executable_block_at blocks ~offset with
    | Some _ as found -> found
    | None -> Option.bind doc (fun doc -> prose_at doc blocks ~offset)
  in
  Option.bind target (fun (_, b) ->
      Refs.of_block b
      |> List.find_map (fun (r : Refs.occurrence) ->
          match r.note with
          | Some n when offset >= n.note_start && offset <= r.name_stop ->
              Some (n.note_path, r.name)
          | _ -> None))

let fields_markdown fields =
  fields
  |> List.map (fun (k, s) -> Printf.sprintf "- `%s`: %s" k (Shape.type_name s))
  |> String.concat "\n"

(* hover for the path segment under the cursor, typed against the
   alias's inferred shape *)
let segment_hover ~resolve ~value_of (r : Refs.occurrence) segs ~offset =
  Option.bind
    (List.find_index (fun (_, (s, e)) -> offset >= s && offset < e) segs)
    (fun k ->
      let upto = List.filteri (fun j _ -> j <= k) segs in
      let h_start, h_stop = snd (List.nth segs k) in
      let path = path_until segs ~index:(k + 1) (ref_head r) in
      match (resolve (List.map fst upto) : Shape.resolution) with
      | Found s ->
          let body =
            match s with
            | Shape.Object_ fields when fields <> [] ->
                Printf.sprintf "**%s** — object\n\n%s" path
                  (fields_markdown fields)
            | s -> Printf.sprintf "**%s** — `%s`" path (Shape.type_name s)
          in
          let value_line =
            match value_of (List.map fst upto) with
            | Some v ->
                Printf.sprintf "\n\nlast value: `%s`" (Json_value.preview v)
            | None -> ""
          in
          Some
            {
              h_start;
              h_stop;
              markdown =
                body ^ value_line
                ^ "\n\n_inferred from the last successful run_";
            }
      | Missing { segment; available; _ } ->
          let hint =
            match Shape.suggest segment available with
            | Some s -> Printf.sprintf " — did you mean '%s'?" s
            | None -> ""
          in
          Some
            {
              h_start;
              h_stop;
              markdown =
                Printf.sprintf "**%s** — field not found in the last response%s"
                  path hint;
            }
      | Not_object _ | Opaque -> None)

(* One line, bounded: an env value can hold a whole JSON document. The cut
   backs off to a UTF-8 boundary so the preview stays valid text. *)
let env_value_preview ?(max_len = 80) v =
  let line, cut =
    match String.index_opt v '\n' with
    | Some i -> (String.sub v 0 i, true)
    | None -> (v, false)
  in
  if String.length line <= max_len then if cut then line ^ " …" else line
  else
    let rec back i =
      if i > 0 && Char.code line.[i] land 0xC0 = 0x80 then back (i - 1) else i
    in
    String.sub line 0 (back max_len) ^ "…"

let value_line_of = function
  | Some v -> Printf.sprintf "\n\nlast value: `%s`" (Json_value.preview v)
  | None -> ""

(* hover on a ref naming another note: what is wrong with it, else the
   same typed shape and last value a local ref shows, named with its note *)
let cross_hover ~notes (n : Refs.note_ref) (b : Block.t) (r : Refs.occurrence)
    ~offset =
  let whole markdown =
    { h_start = r.ref_start; h_stop = r.ref_stop; markdown }
  in
  match resolve_cross ~notes n r.name with
  | Unchecked ->
      whole
        (Printf.sprintf
           "**%s** — block alias in note `%s` (no vault to check it against)"
           r.name n.note_path)
  | Self ->
      whole
        (Printf.sprintf "**%s** — points to this note: write `{{%s}}`"
           n.note_path r.local_text)
  | No_note ->
      whole
        (Printf.sprintf "**%s** — unknown note (no such note in the vault)"
           n.note_path)
  | No_alias ->
      whole
        (Printf.sprintf
           "**%s** — unknown block alias (`%s` declares no alias=%s)" r.name
           n.note_path r.name)
  | Found_in (note, decl) -> (
      let ctx = cross_ctx note decl r.name in
      let segs = segments_of b r in
      let fix =
        if r.has_path then
          missing_response_of ~decl ~ctx:(fun () -> ctx) r (List.map fst segs)
        else None
      in
      let typed_hover =
        match ctx with
        | Some c when r.has_path ->
            segment_hover ~resolve:c.resolve ~value_of:c.value r segs ~offset
        | _ -> None
      in
      match (fix, typed_hover) with
      | Some fixed, _ ->
          whole
            (Printf.sprintf "**{{%s}}** — missing `response`: use `{{%s}}`"
               r.text fixed)
      | None, Some h -> h
      | None, None ->
          let value_line =
            value_line_of
              (Option.bind ctx (fun c -> c.value (List.map fst segs)))
          in
          let no_result =
            if
              List.mem_assoc r.name note.note_values
              || List.mem_assoc r.name note.note_shapes
            then ""
            else "\n\n_no saved result yet_"
          in
          whole
            (Printf.sprintf
               "**%s** — block alias in `%s`, declared on line %d (` ```%s `)\n\n\
                `{{%s}}`"
               r.name n.note_path (decl.open_line + 1) decl.lang r.text
            ^ value_line ^ no_result))

(* [env_keys] comes from the caller (the IO shell reads names +
   [is_secret] from storage). [env_values] holds the literal values of the
   active env's non-secret vars and [env_name] that env's name; secret
   values never reach this layer. *)
(* [doc] enables hover on refs in prose (outside every fence): they show
   the same information, resolved against the blocks above. *)
let hover_at ?doc ?(env_keys = []) ?env_name ?(env_values = []) ?(shapes = [])
    ?(values = []) ?notes blocks ~offset =
  let target =
    match executable_block_at blocks ~offset with
    | Some _ as found -> found
    | None -> Option.bind doc (fun doc -> prose_at doc blocks ~offset)
  in
  let cross_under (b : Block.t) =
    Refs.of_block b
    |> List.find_map (fun (r : Refs.occurrence) ->
        match r.note with
        | Some n when offset >= r.ref_start && offset < r.ref_stop -> Some (n, r)
        | _ -> None)
  in
  match target with
  | None -> None
  | Some (_, b) when cross_under b <> None ->
      Option.map
        (fun (n, r) -> cross_hover ~notes n b r ~offset)
        (cross_under b)
  | Some (i, b) ->
      Refs.of_block b
      |> List.find_opt (fun (r : Refs.occurrence) ->
          offset >= r.ref_start && offset < r.ref_stop)
      |> Option.map (fun (r : Refs.occurrence) ->
          let scope = aliases_above blocks ~index:i in
          let ctx = typed_ctx ~shapes ~values ~blocks ~index:i ~scope r.name in
          let typed_hover =
            match ctx with
            | Some ctx when r.has_path ->
                segment_hover ~resolve:ctx.resolve ~value_of:ctx.value r
                  (segments_of b r) ~offset
            | _ -> None
          in
          let value_line =
            match ctx with
            | Some c -> (
                match c.value (List.map fst (segments_of b r)) with
                | Some v ->
                    Printf.sprintf "\n\nlast value: `%s`" (Json_value.preview v)
                | None -> "")
            | None -> ""
          in
          (* a path that skips [response] resolves to nothing at run time:
             say so instead of typing it against the envelope *)
          let fix =
            if r.has_path then
              missing_response ~shapes ~values ~blocks ~index:i ~scope r
                (List.map fst (segments_of b r))
            else None
          in
          match (fix, typed_hover) with
          | Some fixed, _ ->
              {
                h_start = r.ref_start;
                h_stop = r.ref_stop;
                markdown =
                  Printf.sprintf "**{{%s}}** — missing `response`: use `{{%s}}`"
                    r.text fixed;
              }
          | None, Some h -> h
          | None, None when r.name = prev_name ->
              let markdown =
                match prev_decl blocks ~index:i with
                | Some (decl : Block.t) ->
                    Printf.sprintf
                      "**%s** — previous block (alias '%s', line %d)\n\n\
                       `{{%s}}`"
                      prev_name
                      (Option.value decl.alias ~default:"")
                      (decl.open_line + 1) r.text
                | None ->
                    Printf.sprintf "**%s** — no previous block to reference"
                      prev_name
              in
              {
                h_start = r.ref_start;
                h_stop = r.ref_stop;
                markdown = markdown ^ value_line;
              }
          | None, None ->
              let markdown =
                match
                  ( r.has_path,
                    List.assoc_opt r.name scope,
                    List.assoc_opt r.name env_keys )
                with
                | _, Some (decl : Block.t), _ ->
                    Printf.sprintf
                      "**%s** — block alias declared on line %d (` ```%s `)\n\n\
                       `{{%s}}`"
                      r.name (decl.open_line + 1) decl.lang r.text
                | true, None, _ ->
                    Printf.sprintf
                      "**%s** — unknown block alias (no block above declares \
                       it)"
                      r.name
                | false, None, Some is_secret -> (
                    let source =
                      match env_name with
                      | Some env -> Printf.sprintf "from `%s`" env
                      | None -> "in the active environment"
                    in
                    match (is_secret, List.assoc_opt r.name env_values) with
                    | true, _ ->
                        Printf.sprintf
                          "**%s** — secret environment variable %s (value \
                           never shown)"
                          r.name source
                    | false, Some v ->
                        Printf.sprintf
                          "**%s** — environment variable %s\n\nvalue: `%s`"
                          r.name source (env_value_preview v)
                    | false, None ->
                        Printf.sprintf "**%s** — environment variable %s" r.name
                          source)
                | false, None, None when env_keys <> [] ->
                    Printf.sprintf
                      "**%s** — unknown variable (not in %s, no block above \
                       declares it)"
                      r.name
                      (match env_name with
                      | Some env -> Printf.sprintf "`%s`" env
                      | None -> "the active environment")
                | false, None, None ->
                    Printf.sprintf
                      "**%s** — environment variable or block alias (resolved \
                       at run time)"
                      r.name
              in
              {
                h_start = r.ref_start;
                h_stop = r.ref_stop;
                markdown = markdown ^ value_line;
              })

type completion_item = {
  label : string;
  is_env : bool;
  secret : bool;
  field_type : string option;
      (** [Some type] when the item is a field (or an array index) of an
          inferred shape *)
  block_lang : string option;
      (** fence lang of the declaring block, for block alias items *)
  sort_text : string option;
      (** sort key when the label's order is not the wanted one (array indices
          sort numerically) *)
  value_hint : string option;
      (** short preview of the item's value in the last stored result
          ([Json_value.hint]), for field and index items *)
  has_result : bool;  (** a block alias item whose block has a stored result *)
  entry : entry_kind option;
      (** a vault folder or note, for the note path of a ref to another note *)
}

let blank_item label =
  {
    label;
    is_env = false;
    secret = false;
    field_type = None;
    block_lang = None;
    sort_text = None;
    value_hint = None;
    has_result = false;
    entry = None;
  }

(* array levels offer at most this many indices *)
let max_index_items = 50

(* "req1.response.bo" -> alias + complete segments (the partial last
   segment is the client's filter prefix, not a path step); [None] when
   the text between the braces is not a plain dotted path *)
let parse_path_prefix typed =
  let valid c =
    (c >= 'a' && c <= 'z')
    || (c >= 'A' && c <= 'Z')
    || (c >= '0' && c <= '9')
    || c = '_' || c = '.' || c = '[' || c = ']' || c = '$'
  in
  if not (String.for_all valid typed) then None
  else
    match String.split_on_char '.' typed with
    | alias :: (_ :: _ as rest) ->
        (* [items[0]] steps into the array like [items.0] *)
        let split_index s =
          match String.split_on_char '[' s with
          | name :: indices ->
              name
              :: List.map
                   (fun i ->
                     if String.ends_with ~suffix:"]" i then
                       String.sub i 0 (String.length i - 1)
                     else "")
                   indices
          | [] -> [ s ]
        in
        let complete =
          List.filteri (fun j _ -> j < List.length rest - 1) rest
          |> List.concat_map split_index
        in
        if alias = "" || List.exists (fun s -> s = "") complete then None
        else Some (alias, complete)
    | _ -> None

(* Start of the ref body when [offset] sits inside a [{{] opened earlier on
   the same line with no [}}] in between; [None] otherwise. *)
let ref_open_at doc ~offset =
  let rec back j =
    if j < 1 then None
    else if doc.[j - 1] = '{' && doc.[j] = '{' then Some (j + 1)
    else if doc.[j - 1] = '}' && doc.[j] = '}' then None
    else if doc.[j] = '\n' then None
    else back (j - 1)
  in
  if offset <= 0 || String.length doc = 0 then None
  else back (min (offset - 1) (String.length doc - 1))

(* Path completion for a shell alias that has not recorded a shape yet: a
   shell result always carries the same fields. Completion only — the ref
   stays untyped for diagnostics and hover. *)
let shell_fallback_ctx ~blocks ~index ~scope name =
  match decl_of ~blocks ~index ~scope name with
  | Some (decl : Block.t) when Block.is_shell decl ->
      Some
        (ctx_of_shape ~decl ~is_prev:(name = prev_name) ~value_src:None
           Shape.shell_result)
  | _ -> None

(* field and index items of the level after [segments] *)
let field_items ctx segments =
  let item ?sort_text ?value label shape =
    {
      (blank_item label) with
      field_type = Some (Shape.type_name shape);
      sort_text;
      value_hint = Option.map Json_value.hint value;
    }
  in
  match ctx.level segments with
  | None -> []
  | Some (Shape.Fields fields) ->
      List.map
        (fun (k, s) -> item ?value:(ctx.value (segments @ [ k ])) k s)
        fields
  | Some (Shape.Elements el) ->
      (* the stored array's real indices when there is one, else the first
         index of the sampled element *)
      let elements =
        match ctx.value segments with
        | Some (Json_value.Array_ (_ :: _ as items)) ->
            List.filteri (fun j _ -> j < max_index_items) items
            |> List.map (fun v -> (Shape.of_value v, Some v))
        | _ -> [ (el, None) ]
      in
      List.mapi
        (fun j (s, value) ->
          item ~sort_text:(Printf.sprintf "%06d" j) ?value (string_of_int j) s)
        elements

let alias_item ~shapes ~values (a, (decl : Block.t)) =
  {
    (blank_item a) with
    block_lang = Some decl.lang;
    has_result = List.mem_assoc a values || List.mem_assoc a shapes;
  }

(* entries of a vault folder, leaving out this note *)
let entry_items (ns : notes) dir =
  ns.entries dir
  |> List.filter (fun (name, kind) ->
      kind = Folder_entry
      || not (same_note (if dir = "" then name else dir ^ "/" ^ name) ns.self))
  |> List.map (fun (name, kind) -> { (blank_item name) with entry = Some kind })

let rindex_sub s sub =
  let n = String.length sub in
  let rec go i =
    if i < 0 then None else if String.sub s i n = sub then Some i else go (i - 1)
  in
  go (String.length s - n)

(* Completion once the typed ref names a path ([typed] holds a [/]): after
   [<note>.md/] the note's aliases, then its result fields after
   [<note>.md/alias.]; before that, the entries of the folder typed so far. *)
let cross_completion (ns : notes) typed =
  let in_note =
    match rindex_sub typed ".md/" with
    | Some k ->
        let note = String.sub typed 0 (k + 3) in
        let rest = String.sub typed (k + 4) (String.length typed - k - 4) in
        if String.contains rest '/' then None else Some (note, rest)
    | None -> None
  in
  match in_note with
  | Some (note, _) when same_note note ns.self -> []
  | Some (note, rest) -> (
      match ns.lookup note with
      | None -> []
      | Some nt -> (
          if not (String.contains rest '.') then
            List.filter_map
              (fun (b : Block.t) ->
                match b.alias with
                | Some a when Block.is_executable b -> Some (a, b)
                | _ -> None)
              nt.note_blocks
            |> List.fold_left
                 (fun acc (a, b) ->
                   if List.mem_assoc a acc then acc else (a, b) :: acc)
                 []
            |> List.rev
            |> List.map
                 (alias_item ~shapes:nt.note_shapes ~values:nt.note_values)
          else
            match parse_path_prefix rest with
            | None -> []
            | Some (alias, segments) -> (
                match decl_in_note nt.note_blocks alias with
                | None -> []
                | Some decl -> (
                    match
                      match cross_ctx nt decl alias with
                      | Some ctx -> Some ctx
                      | None when Block.is_shell decl ->
                          Some
                            (ctx_of_shape ~decl ~is_prev:false ~value_src:None
                               Shape.shell_result)
                      | None -> None
                    with
                    | None -> []
                    | Some ctx -> field_items ctx segments))))
  | None ->
      let dir = String.sub typed 0 (String.rindex typed '/') in
      if Vault_path.safe_segments dir = None then [] else entry_items ns dir

(* completion inside an open [{{] before the cursor (no closing [}}]
   between). Without a dot it offers the aliases in scope, the environment
   variable names supplied by the caller and, given [notes], the vault's
   top-level folders and notes; after a dot it offers the fields of the
   alias's inferred shape; a typed [/] switches to note paths
   ([cross_completion]). *)
let completion_at ?(env_keys = []) ?(shapes = []) ?(values = []) ?notes doc
    blocks ~offset =
  match executable_block_at blocks ~offset with
  | None -> []
  | Some (i, _) -> (
      match ref_open_at doc ~offset with
      | None -> []
      | Some p -> (
          let scope = aliases_above blocks ~index:i in
          let typed = String.sub doc p (offset - p) in
          match (notes, String.contains typed '/') with
          | Some ns, true -> cross_completion ns typed
          (* a note path with no vault to read it from *)
          | None, true -> []
          | _, false -> (
              match parse_path_prefix typed with
              | Some (alias, segments) -> (
                  match
                    match
                      typed_ctx ~shapes ~values ~blocks ~index:i ~scope alias
                    with
                    | Some ctx -> Some ctx
                    | None -> shell_fallback_ctx ~blocks ~index:i ~scope alias
                  with
                  | None -> []
                  | Some ctx -> field_items ctx segments)
              | None -> (
                  List.map (alias_item ~shapes ~values) scope
                  @ List.map
                      (fun (k, secret) ->
                        { (blank_item k) with is_env = true; secret })
                      env_keys
                  @
                  match notes with
                  | Some ns when not (String.contains typed '.') ->
                      entry_items ns ""
                  | _ -> []))))
