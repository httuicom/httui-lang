(* The vault a document belongs to, for matching storage rows keyed by a
   vault-relative path. The client's root (rootUri) wins when the document
   lies under it; otherwise the nearest ancestor holding a vault marker
   ([envs/] or [.httui/]) is the root. *)

let ( / ) = Filename.concat

(* document URIs yield backslash paths on Windows *)
let normalize p = String.map (fun c -> if c = '\\' then '/' else c) p

(* URI-to-path conversions sometimes keep a leading slash before a
   Windows drive letter ("/C:/x") *)
let strip_drive_slash p =
  if
    String.length p >= 3
    && p.[0] = '/'
    && ((p.[1] >= 'A' && p.[1] <= 'Z') || (p.[1] >= 'a' && p.[1] <= 'z'))
    && p.[2] = ':'
  then String.sub p 1 (String.length p - 1)
  else p

let clean p =
  let p = normalize (strip_drive_slash p) in
  let n = String.length p in
  if n > 1 && p.[n - 1] = '/' then String.sub p 0 (n - 1) else p

(* set from the client's initialize params *)
let client_root : string option ref = ref None
let set_client_root p = client_root := Option.map clean p
let is_dir p = Sys.file_exists p && Sys.is_directory p

let rec marker_root dir =
  if is_dir (dir / "envs") || is_dir (dir / ".httui") then Some dir
  else
    let parent = Filename.dirname dir in
    if parent = dir then None else marker_root parent

let under ~root path =
  let prefix = root ^ "/" in
  String.length path > String.length prefix
  && String.sub path 0 (String.length prefix) = prefix

(** [file_path] relative to its vault root, with forward slashes; [None] when no
    root is known for it *)
let relative_path ~file_path =
  let path = clean file_path in
  let root =
    match !client_root with
    | Some root when under ~root path -> Some root
    | _ -> Option.map clean (marker_root (Filename.dirname path))
  in
  Option.bind root (fun root ->
      if under ~root path then
        Some
          (String.sub path
             (String.length root + 1)
             (String.length path - String.length root - 1))
      else None)
