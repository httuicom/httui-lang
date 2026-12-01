(* Pure path handling for matching storage rows to a document. Producers
   spell the same path differently — backslashes or slashes, a "/C:/" left
   over from a file URI, an upper- or lower-case drive letter, a trailing
   slash — so every comparison goes through [canonical] on both sides.
   Filesystem access (is there a vault marker here?) is the caller's
   [is_dir], which keeps this module testable with any platform's paths. *)

let is_letter c = (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z')

(** forward slashes, no "/" before a drive letter, a lower-case drive letter, no
    trailing slash *)
let canonical p =
  let p = String.map (fun c -> if c = '\\' then '/' else c) p in
  let p =
    if String.length p >= 3 && p.[0] = '/' && is_letter p.[1] && p.[2] = ':'
    then String.sub p 1 (String.length p - 1)
    else p
  in
  let p =
    if String.length p >= 2 && is_letter p.[0] && p.[1] = ':' then
      String.make 1 (Char.lowercase_ascii p.[0])
      ^ String.sub p 1 (String.length p - 1)
    else p
  in
  let n = String.length p in
  if n > 1 && p.[n - 1] = '/' then String.sub p 0 (n - 1) else p

(* canonical [path] strictly below canonical [root] *)
let under ~root path =
  let prefix = if String.ends_with ~suffix:"/" root then root else root ^ "/" in
  String.length path > String.length prefix
  && String.sub path 0 (String.length prefix) = prefix

(* parent of a canonical path; [None] at a root ("/", "c:", "c:/") *)
let parent p =
  match String.rindex_opt p '/' with
  | None -> None
  | Some 0 -> if p = "/" then None else Some "/"
  | Some i when i = String.length p - 1 -> None
  | Some i -> Some (String.sub p 0 i)

let join dir name =
  if String.ends_with ~suffix:"/" dir then dir ^ name else dir ^ "/" ^ name

(* nearest ancestor of canonical [dir] (itself included) holding a vault
   marker: an [envs/] or [.httui/] directory *)
let rec marker_root ~is_dir dir =
  if is_dir (join dir "envs") || is_dir (join dir ".httui") then Some dir
  else Option.bind (parent dir) (marker_root ~is_dir)

(** canonical vault root of [file_path]: the client's root when the document
    lies under it, else the nearest ancestor holding a vault marker; [None] when
    no root is known *)
let root ~client_root ~is_dir file_path =
  let path = canonical file_path in
  match Option.map canonical client_root with
  | Some root when under ~root path -> Some root
  | _ -> Option.bind (parent path) (marker_root ~is_dir)

(** [file_path] relative to its vault root ([root]), with forward slashes;
    [None] when no root is known *)
let relative ~client_root ~is_dir file_path =
  let path = canonical file_path in
  Option.bind (root ~client_root ~is_dir file_path) (fun root ->
      if under ~root path then
        let skip =
          String.length root
          + if String.ends_with ~suffix:"/" root then 0 else 1
        in
        Some (String.sub path skip (String.length path - skip))
      else None)

(** [Some segments] when [note] is a vault-relative path that stays inside the
    vault: non-empty segments, none of them [.] or [..], no backslash or drive
    colon *)
let safe_segments note =
  let segments = String.split_on_char '/' note in
  if
    List.for_all
      (fun s ->
        s <> "" && s <> "." && s <> ".."
        && (not (String.contains s '\\'))
        && not (String.contains s ':'))
      segments
  then Some segments
  else None

(** Whether a storage row keyed by [stored] belongs to the document at
    [file_path] ([relative] = its vault-relative path). Writers store either the
    absolute path or the vault-relative one; both match exactly, so a root
    [api.md] never matches [team/api.md]. Only when no vault root is known does
    a relative key match by suffix. *)
let row_matches ~file_path ~relative stored =
  let file_path = canonical file_path and stored = canonical stored in
  stored = file_path
  ||
  match relative with
  | Some rel -> stored = canonical rel
  | None -> String.ends_with ~suffix:("/" ^ stored) file_path
