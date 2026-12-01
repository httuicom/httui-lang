(* The vault a document belongs to, for matching storage rows keyed by a
   vault-relative path: the client's root (rootUri) when the document lies
   under it, else the nearest ancestor holding a vault marker. The path
   logic is the pure [Vault_path]; this module adds the client's root and
   the filesystem. *)

(* set from the client's initialize params *)
let client_root : string option ref = ref None
let set_client_root p = client_root := p
let is_dir p = Sys.file_exists p && Sys.is_directory p

(** [file_path] relative to its vault root, with forward slashes; [None] when no
    root is known for it *)
let relative_path ~file_path =
  Httui_lang.Vault_path.relative ~client_root:!client_root ~is_dir file_path

(** canonical vault root of [file_path]; [None] when none is known *)
let root ~file_path =
  Httui_lang.Vault_path.root ~client_root:!client_root ~is_dir file_path
