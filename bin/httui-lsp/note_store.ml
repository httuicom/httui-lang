(* Other notes of the document's vault, for refs that name one
   ([{{notes/api/auth.md/login.response}}]). A note path is vault-relative;
   the vault root is the one storage rows are matched against ([Vault.root]),
   so the note's results are found under the same key the executor wrote.
   Notes are read from disk — the runtime resolves the same files — and
   only paths that stay under the root are opened. *)

let ( / ) = Filename.concat

(* dirs the app's file tree leaves out *)
let skipped name =
  name = "" || name.[0] = '.' || name = "node_modules" || name = "target"

let is_dir p = try Sys.is_directory p with Sys_error _ -> false

(* A note checked out with CRLF endings must scan like the LF buffer the
   editor sends; dropping the CR before each LF keeps every line and column
   position. *)
let lf text =
  if not (String.contains text '\r') then text
  else
    let n = String.length text in
    let b = Buffer.create n in
    String.iteri
      (fun i c ->
        if not (c = '\r' && i + 1 < n && text.[i + 1] = '\n') then
          Buffer.add_char b c)
      text;
    Buffer.contents b

let read_file path =
  try Some (lf (In_channel.with_open_bin path In_channel.input_all))
  with Sys_error _ -> None

let readdir dir = try Sys.readdir dir with Sys_error _ -> [||]
let is_note name = Filename.check_suffix name ".md"

(* absolute path of a vault-relative [note] under [root]; [None] when the
   path would leave the vault *)
let path_under ~root note =
  Option.map
    (fun segments -> List.fold_left ( / ) root segments)
    (Httui_lang.Vault_path.safe_segments note)

let file_exists p = Sys.file_exists p && not (is_dir p)

(** [`Missing_shapes] reads stored values only for aliases without a shape (what
    diagnostics need — bodies cost more than shapes); [`All] for hover and
    completion, which preview values *)
let lookup ~root ~values note : Httui_lang.Analyze.note option =
  match path_under ~root note with
  | Some path when file_exists path -> (
      match read_file path with
      | None -> None
      | Some text ->
          let shapes = Schema_store.shapes_for ~file_path:path in
          let skip =
            match values with
            | `Missing_shapes -> List.map fst shapes
            | `All -> []
          in
          Some
            {
              note_blocks = Httui_lang.Fence_scanner.scan text;
              note_shapes = shapes;
              note_values = Result_store.values_for ~skip ~file_path:path ();
            })
  | _ -> None

(* bounded: a vault is small, but a symlink loop or a huge tree must not
   stall a completion request *)
let max_depth = 8

let rec has_note ~depth dir =
  depth <= max_depth
  && Array.exists
       (fun name ->
         (not (skipped name))
         &&
         let p = dir / name in
         if is_dir p then has_note ~depth:(depth + 1) p else is_note name)
       (readdir dir)

(** children of the vault-relative folder [dir] ([""] = the root) that lead to
    notes: folders holding a note somewhere below, and [.md] files *)
let entries ~root dir : (string * Httui_lang.Analyze.entry_kind) list =
  let abs = if dir = "" then Some root else path_under ~root dir in
  match abs with
  | Some abs when is_dir abs ->
      readdir abs |> Array.to_list |> List.sort compare
      |> List.filter_map (fun name ->
          let p = abs / name in
          if skipped name then None
          else if is_dir p then
            if has_note ~depth:1 p then
              Some (name, Httui_lang.Analyze.Folder_entry)
            else None
          else if is_note name then Some (name, Httui_lang.Analyze.Note_entry)
          else None)
  | _ -> []

(* one lookup per note path per request: analysis asks for the same note
   for every check of every ref naming it *)
let memo f =
  let tbl = Hashtbl.create 4 in
  fun k ->
    match Hashtbl.find_opt tbl k with
    | Some v -> v
    | None ->
        let v = f k in
        Hashtbl.add tbl k v;
        v

(** the cross-note context of the document at absolute [file_path]; [None]
    outside a known vault *)
let notes_for ?(values = `All) ~file_path () : Httui_lang.Analyze.notes option =
  match (Vault.root ~file_path, Vault.relative_path ~file_path) with
  | Some root, Some self ->
      Some
        {
          self;
          lookup = memo (lookup ~root ~values);
          entries = memo (entries ~root);
        }
  | _ -> None

(** absolute path and text of the note at vault-relative [note] *)
let read ~file_path note =
  Option.bind (Vault.root ~file_path) (fun root ->
      match path_under ~root note with
      | Some path when file_exists path ->
          Option.map (fun text -> (path, text)) (read_file path)
      | _ -> None)
