(* Integration test: drives the real httui-lsp binary over stdio with
   JSON-RPC and asserts the diagnostics/hover/completion behavior end to
   end. This is the headless E2E gate for the language features. *)

let failures = ref 0

let check name cond =
  if cond then Printf.printf "ok - %s\n" name
  else begin
    incr failures;
    Printf.printf "FAIL - %s\n" name
  end

let server = "../bin/httui-lsp/httui_lsp.exe"

type client = { ic : in_channel; oc : out_channel }

let spawn_server ?(args = []) ?(env_extra = []) () =
  let from_server, server_stdout = Unix.pipe () in
  let server_stdin, to_server = Unix.pipe () in
  let overridden k =
    List.exists
      (fun (k', _) ->
        String.length k > String.length k'
        && k' ^ "=" = String.sub k 0 (String.length k' + 1))
      env_extra
  in
  let env =
    Array.append
      (Array.of_list
         (List.filter
            (fun e -> not (overridden e))
            (Array.to_list (Unix.environment ()))))
      (Array.of_list (List.map (fun (k, v) -> k ^ "=" ^ v) env_extra))
  in
  let _pid =
    Unix.create_process_env server
      (Array.of_list (server :: args))
      env server_stdin server_stdout Unix.stderr
  in
  Unix.close server_stdout;
  Unix.close server_stdin;
  {
    ic = Unix.in_channel_of_descr from_server;
    oc = Unix.out_channel_of_descr to_server;
  }

let c1 = spawn_server ()

let send_to client json =
  let body = Yojson.Safe.to_string json in
  Printf.fprintf client.oc "Content-Length: %d\r\n\r\n%s" (String.length body)
    body;
  flush client.oc

let recv_from client =
  let len = ref (-1) in
  let rec headers () =
    let line = input_line client.ic in
    let line =
      let n = String.length line in
      if n > 0 && line.[n - 1] = '\r' then String.sub line 0 (n - 1) else line
    in
    if line = "" then ()
    else begin
      (match String.index_opt line ':' with
      | Some i
        when String.lowercase_ascii (String.sub line 0 i) = "content-length" ->
          len :=
            int_of_string
              (String.trim
                 (String.sub line (i + 1) (String.length line - i - 1)))
      | _ -> ());
      headers ()
    end
  in
  headers ();
  Yojson.Safe.from_string (really_input_string client.ic !len)

let send json = send_to c1 json
let recv () = recv_from c1
let member k json = match json with `Assoc l -> List.assoc_opt k l | _ -> None

let contains hay needle =
  let n = String.length needle in
  let rec go i =
    i + n <= String.length hay && (String.sub hay i n = needle || go (i + 1))
  in
  go 0

let doc_bad =
  "# nota\n\n\
   ```http alias=req1\n\
   GET https://api.example.com/users\n\
   ```\n\n\
   ```http alias=req2\n\
   GET https://x.dev/{{ghost.id}}?u={{req1.body.id}}\n\
   ```\n"

let doc_fixed =
  "# nota\n\n\
   ```http alias=ghost\n\
   GET https://api.example.com/users\n\
   ```\n\n\
   ```http alias=req2\n\
   GET https://x.dev/{{ghost.id}}\n\
   ```\n"

(* [params = None] omits the field entirely — Jsonrpc rejects
   [params: null] (spec-strict) *)
let req ?params id method_ =
  `Assoc
    ([
       ("jsonrpc", `String "2.0"); ("id", `Int id); ("method", `String method_);
     ]
    @ match params with Some p -> [ ("params", p) ] | None -> [])

let notif ?params method_ =
  `Assoc
    ([ ("jsonrpc", `String "2.0"); ("method", `String method_) ]
    @ match params with Some p -> [ ("params", p) ] | None -> [])

let text_doc = `Assoc [ ("uri", `String "file:///t.md") ]

let () =
  (* initialize *)
  send
    (req 1 "initialize"
       ~params:
         (`Assoc
            [
              ("processId", `Null);
              ("rootUri", `Null);
              ("capabilities", `Assoc []);
            ]));
  let init = recv () in
  let caps = Option.bind (member "result" init) (member "capabilities") in
  check "initialize declares hover"
    (Option.bind caps (member "hoverProvider") = Some (`Bool true));
  check "initialize declares completion"
    (Option.is_some (Option.bind caps (member "completionProvider")));
  check "completion triggers on ref braces, qualifier dots and note paths"
    (Option.bind
       (Option.bind caps (member "completionProvider"))
       (member "triggerCharacters")
    = Some (`List [ `String "{"; `String "."; `String "/" ]));
  (* vanilla client did not announce httui.* kinds: the legend must hold
     only the downgraded fallbacks; httui.note's fallback comes after the
     sorted first legend, so no earlier index moved *)
  let legend_types =
    Option.bind
      (Option.bind
         (Option.bind caps (member "semanticTokensProvider"))
         (member "legend"))
      (member "tokenTypes")
  in
  check "vanilla legend downgrades to fallbacks"
    (legend_types
    = Some
        (`List
           [
             `String "comment";
             `String "keyword";
             `String "number";
             `String "operator";
             `String "parameter";
             `String "property";
             `String "string";
             `String "variable";
             `String "namespace";
           ]));
  send (notif "initialized" ~params:(`Assoc []));

  (* didOpen pushes diagnostics for the unknown alias *)
  send
    (notif "textDocument/didOpen"
       ~params:
         (`Assoc
            [
              ( "textDocument",
                `Assoc
                  [
                    ("uri", `String "file:///t.md");
                    ("languageId", `String "markdown");
                    ("version", `Int 1);
                    ("text", `String doc_bad);
                  ] );
            ]));
  let diag1 = recv () in
  check "publishDiagnostics notification"
    (member "method" diag1 = Some (`String "textDocument/publishDiagnostics"));
  let diags =
    match Option.bind (member "params" diag1) (member "diagnostics") with
    | Some (`List l) -> l
    | _ -> []
  in
  let message_of d =
    match member "message" d with Some (`String m) -> m | _ -> ""
  in
  (* the second is [{{req1.body.id}}], which skips [response] *)
  check "an error for ghost and a warning for req1" (List.length diags = 2);
  check "diagnostic message names ghost"
    (List.exists
       (fun d ->
         member "severity" d = Some (`Int 1) && contains (message_of d) "ghost")
       diags);
  check "a ref without response says how to write it, before any run"
    (List.exists
       (fun d ->
         member "severity" d = Some (`Int 2)
         && contains (message_of d)
              "Missing `response`: use {{req1.response.body.id}}")
       diags);

  (* hover over ghost (line 7, character 21) *)
  send
    (req 2 "textDocument/hover"
       ~params:
         (`Assoc
            [
              ("textDocument", text_doc);
              ("position", `Assoc [ ("line", `Int 7); ("character", `Int 21) ]);
            ]));
  let hov = recv () in
  check "hover says unknown"
    (match
       Option.bind
         (Option.bind (member "result" hov) (member "contents"))
         (member "value")
     with
    | Some (`String v) -> contains v "unknown"
    | _ -> false);

  (* completion right after the second {{ (line 7, character 35) *)
  send
    (req 3 "textDocument/completion"
       ~params:
         (`Assoc
            [
              ("textDocument", text_doc);
              ("position", `Assoc [ ("line", `Int 7); ("character", `Int 35) ]);
            ]));
  let comp = recv () in
  check "completion offers req1"
    (match member "result" comp with
    | Some (`List (item :: _)) -> member "label" item = Some (`String "req1")
    | _ -> false);

  (* didChange fixing the alias clears diagnostics *)
  send
    (notif "textDocument/didChange"
       ~params:
         (`Assoc
            [
              ( "textDocument",
                `Assoc [ ("uri", `String "file:///t.md"); ("version", `Int 2) ]
              );
              ( "contentChanges",
                `List [ `Assoc [ ("text", `String doc_fixed) ] ] );
            ]));
  let diag2 = recv () in
  let diags2 =
    match Option.bind (member "params" diag2) (member "diagnostics") with
    | Some (`List l) -> l
    | _ -> [ `Null ]
  in
  check "diagnostics cleared after fix" (diags2 = []);

  (* semantic tokens on the vanilla client: data well-formed *)
  send
    (req 4 "textDocument/semanticTokens/full"
       ~params:(`Assoc [ ("textDocument", text_doc) ]));
  let toks = recv () in
  let data =
    match Option.bind (member "result" toks) (member "data") with
    | Some (`List l) -> l
    | _ -> []
  in
  check "semantic tokens data non-empty, stride 5"
    (List.length data > 0 && List.length data mod 5 = 0);

  (* --- alias navigation: definition / references / rename ---
     req1 declared on line 2; line 7 has two refs, the second of which
     ([{{req1.req1}}]) carries a path segment named like the alias —
     rename must not touch it. *)
  let nav_doc =
    "# nav\n\n\
     ```http alias=req1\n\
     GET https://api.example.com/users\n\
     ```\n\n\
     ```http alias=req2\n\
     GET https://x.dev/{{req1.body.id}}?a={{req1.req1}}\n\
     ```\n"
  in
  send
    (notif "textDocument/didChange"
       ~params:
         (`Assoc
            [
              ( "textDocument",
                `Assoc [ ("uri", `String "file:///t.md"); ("version", `Int 3) ]
              );
              ("contentChanges", `List [ `Assoc [ ("text", `String nav_doc) ] ]);
            ]));
  let _ = recv () in
  (* cursor inside the first [{{req1...}}] name token on line 7 (char 20
     is the start of [req1]) *)
  let ref_pos = `Assoc [ ("line", `Int 7); ("character", `Int 21) ] in
  let start_of loc = Option.bind (member "range" loc) (member "start") in
  (* definition jumps to the alias value on the declaration line (line 2,
     char 14 — start of [req1] in [alias=req1]) *)
  send
    (req 10 "textDocument/definition"
       ~params:(`Assoc [ ("textDocument", text_doc); ("position", ref_pos) ]));
  let def = recv () in
  check "definition returns the declaration location"
    (match member "result" def with
    | Some (`List [ loc ]) ->
        let s = start_of loc in
        Option.bind s (member "line") = Some (`Int 2)
        && Option.bind s (member "character") = Some (`Int 14)
    | _ -> false);

  (* references with includeDeclaration counts decl + both ref names = 3 *)
  send
    (req 11 "textDocument/references"
       ~params:
         (`Assoc
            [
              ("textDocument", text_doc);
              ("position", ref_pos);
              ("context", `Assoc [ ("includeDeclaration", `Bool true) ]);
            ]));
  let refs_incl = recv () in
  check "references incl declaration = 3"
    (match member "result" refs_incl with
    | Some (`List l) -> List.length l = 3
    | _ -> false);
  send
    (req 12 "textDocument/references"
       ~params:
         (`Assoc
            [
              ("textDocument", text_doc);
              ("position", ref_pos);
              ("context", `Assoc [ ("includeDeclaration", `Bool false) ]);
            ]));
  check "references excl declaration = 2"
    (match member "result" (recv ()) with
    | Some (`List l) -> List.length l = 2
    | _ -> false);

  (* rename edits the decl + both ref names, NOT the path segment that is
     spelled like the alias *)
  send
    (req 13 "textDocument/rename"
       ~params:
         (`Assoc
            [
              ("textDocument", text_doc);
              ("position", ref_pos);
              ("newName", `String "fetchUser");
            ]));
  let ren = recv () in
  let edits =
    match
      Option.bind
        (Option.bind (member "result" ren) (member "changes"))
        (member "file:///t.md")
    with
    | Some (`List l) -> l
    | _ -> []
  in
  check "rename produces 3 edits (decl + 2 ref names, not the path segment)"
    (List.length edits = 3);
  check "every rename edit writes the new name"
    (List.for_all
       (fun e -> member "newText" e = Some (`String "fetchUser"))
       edits);

  (* positional [$prev]: definition resolves to the previous block, but
     rename is a no-op (it has no name token to rewrite) *)
  let prev_doc =
    "# p\n\n\
     ```http alias=req1\n\
     GET https://api.example.com/users\n\
     ```\n\n\
     ```http alias=req2\n\
     GET https://x.dev/{{$prev.body.id}}\n\
     ```\n"
  in
  send
    (notif "textDocument/didChange"
       ~params:
         (`Assoc
            [
              ( "textDocument",
                `Assoc [ ("uri", `String "file:///t.md"); ("version", `Int 4) ]
              );
              ("contentChanges", `List [ `Assoc [ ("text", `String prev_doc) ] ]);
            ]));
  let _ = recv () in
  let prev_pos = `Assoc [ ("line", `Int 7); ("character", `Int 21) ] in
  send
    (req 14 "textDocument/definition"
       ~params:(`Assoc [ ("textDocument", text_doc); ("position", prev_pos) ]));
  check "definition on $prev resolves to the previous block"
    (match member "result" (recv ()) with
    | Some (`List [ loc ]) ->
        Option.bind (start_of loc) (member "line") = Some (`Int 2)
    | _ -> false);
  send
    (req 15 "textDocument/rename"
       ~params:
         (`Assoc
            [
              ("textDocument", text_doc);
              ("position", prev_pos);
              ("newName", `String "whatever");
            ]));
  check "rename on $prev is a no-op (null result)"
    (member "result" (recv ()) = Some `Null);

  (* --- navigation reaches refs in prose, never refs in a non-executable
     fence: rename from a prose ref rewrites the declaration, the prose ref
     and the block ref --- *)
  let prose_nav_doc =
    "# p\n\n\
     ```http alias=req1\n\
     GET /u\n\
     ```\n\n\
     Prose {{req1.response.body}} here\n\n\
     ```json\n\
     {{req1.response.x}}\n\
     ```\n\n\
     ```http alias=req2\n\
     GET /{{req1.response.id}}\n\
     ```\n"
  in
  send
    (notif "textDocument/didChange"
       ~params:
         (`Assoc
            [
              ( "textDocument",
                `Assoc [ ("uri", `String "file:///t.md"); ("version", `Int 5) ]
              );
              ( "contentChanges",
                `List [ `Assoc [ ("text", `String prose_nav_doc) ] ] );
            ]));
  let _ = recv () in
  let prose_pos = `Assoc [ ("line", `Int 6); ("character", `Int 9) ] in
  let line_of loc =
    match Option.bind (start_of loc) (member "line") with
    | Some (`Int l) -> l
    | _ -> -1
  in
  send
    (req 16 "textDocument/rename"
       ~params:
         (`Assoc
            [
              ("textDocument", text_doc);
              ("position", prose_pos);
              ("newName", `String "fetch");
            ]));
  let prose_edits =
    match
      Option.bind
        (Option.bind (member "result" (recv ())) (member "changes"))
        (member "file:///t.md")
    with
    | Some (`List l) -> l
    | _ -> []
  in
  check "rename from a prose ref rewrites the decl, the prose and block refs"
    (List.sort compare (List.map line_of prose_edits) = [ 2; 6; 13 ]
    && List.for_all
         (fun e -> member "newText" e = Some (`String "fetch"))
         prose_edits);
  send
    (req 17 "textDocument/references"
       ~params:
         (`Assoc
            [
              ("textDocument", text_doc);
              ("position", `Assoc [ ("line", `Int 2); ("character", `Int 15) ]);
              ("context", `Assoc [ ("includeDeclaration", `Bool false) ]);
            ]));
  check "references include the prose ref, not the one in a json fence"
    (match member "result" (recv ()) with
    | Some (`List l) -> List.sort compare (List.map line_of l) = [ 6; 13 ]
    | _ -> false);
  send
    (req 18 "textDocument/definition"
       ~params:(`Assoc [ ("textDocument", text_doc); ("position", prose_pos) ]));
  check "definition from a prose ref jumps to the declaration"
    (match member "result" (recv ()) with
    | Some (`List [ loc ]) ->
        line_of loc = 2
        && Option.bind (start_of loc) (member "character") = Some (`Int 14)
    | _ -> false);

  (* shutdown / exit *)
  send (req 9 "shutdown");
  let _ = recv () in
  send (notif "exit");

  (* --- second client: announces httui.* kinds and modifiers --- *)
  let c2 = spawn_server () in
  send_to c2
    (req 1 "initialize"
       ~params:
         (`Assoc
            [
              ("processId", `Null);
              ("rootUri", `Null);
              ( "capabilities",
                `Assoc
                  [
                    ( "textDocument",
                      `Assoc
                        [
                          ( "semanticTokens",
                            `Assoc
                              [
                                ("requests", `Assoc [ ("full", `Bool true) ]);
                                ( "tokenTypes",
                                  `List
                                    [
                                      `String "variable";
                                      `String "property";
                                      `String "httui.alias";
                                      `String "httui.env_var";
                                      `String "httui.ref_path";
                                      `String "boolean";
                                      `String "punctuation";
                                      `String "httui.note";
                                    ] );
                                ( "tokenModifiers",
                                  `List
                                    [
                                      `String "declaration";
                                      `String "unresolved";
                                    ] );
                                ("formats", `List [ `String "relative" ]);
                              ] );
                        ] );
                  ] );
            ]));
  let init2 = recv_from c2 in
  let caps2 = Option.bind (member "result" init2) (member "capabilities") in
  let legend2 =
    match
      Option.bind
        (Option.bind
           (Option.bind caps2 (member "semanticTokensProvider"))
           (member "legend"))
        (member "tokenTypes")
    with
    | Some (`List l) -> l
    | _ -> []
  in
  check "announcing client gets httui.* legend"
    (List.mem (`String "httui.alias") legend2
    && List.mem (`String "httui.ref_path") legend2);
  check "announcing client gets boolean and punctuation, not their fallbacks"
    (List.mem (`String "boolean") legend2
    && List.mem (`String "punctuation") legend2
    && not (List.mem (`String "operator") legend2));
  check "httui.note is appended after the sorted legend, not its fallback"
    (List.rev legend2 |> List.hd = `String "httui.note"
    && not (List.mem (`String "namespace") legend2));
  send_to c2 (notif "initialized" ~params:(`Assoc []));
  send_to c2
    (notif "textDocument/didOpen"
       ~params:
         (`Assoc
            [
              ( "textDocument",
                `Assoc
                  [
                    ("uri", `String "file:///t.md");
                    ("languageId", `String "markdown");
                    ("version", `Int 1);
                    ("text", `String doc_bad);
                  ] );
            ]));
  let _diag = recv_from c2 in
  send_to c2
    (req 2 "textDocument/semanticTokens/full"
       ~params:(`Assoc [ ("textDocument", text_doc) ]));
  let toks2 = recv_from c2 in
  let data2 =
    match Option.bind (member "result" toks2) (member "data") with
    | Some (`List l) -> List.map (function `Int i -> i | _ -> -1) l
    | _ -> []
  in
  (* legend (sorted): boolean=0, comment=1, httui.alias=2, httui.env_var=3,
     httui.ref_path=4, keyword=5, number=6, parameter=7, property=8,
     punctuation=9, string=10, variable=11. Opening fence of req1 on line 2:
     lang [http] at char 3 (keyword=5), info [alias=] at char 8
     (parameter=7), declaration [req1] at char 14 (httui.alias=2, declaration
     bit), then [GET] on line 3 (keyword=5). *)
  check "tokens start with fence lang, info, alias decl, method"
    (match data2 with
    | 2 :: 3 :: 4 :: 5 :: 0 (* ```http -> lang *) :: 0 :: 5 :: 6 :: 7
      :: 0 (* alias= -> fence info *) :: 0 :: 6 :: 4 :: 2
      :: 1 (* req1 -> alias declaration *) :: 1 :: 0 :: 3 :: 5
      :: 0 (* GET -> method *) :: _ ->
        true
    | _ -> false);
  send_to c2 (req 9 "shutdown");
  let _ = recv_from c2 in
  send_to c2 (notif "exit");

  (* --- third client: vault env files enrich completion with env keys,
     --db serves shapes/results --- *)
  let db_path, db_exec =
    let path = Filename.temp_file "httui-lsp-test" ".db" in
    Sys.remove path;
    match Caqti_blocking.connect (Uri.of_string ("sqlite3:" ^ path)) with
    | Error e -> failwith (Caqti_error.show e)
    | Ok conn ->
        let module C = (val conn : Caqti_blocking.CONNECTION) in
        let exec sql =
          let open Caqti_request.Infix in
          match C.exec ((Caqti_type.unit ->. Caqti_type.unit) sql) () with
          | Ok () -> ()
          | Error e -> failwith (Caqti_error.show e)
        in
        exec
          "CREATE TABLE block_schema_cache (file_path TEXT NOT NULL, alias \
           TEXT NOT NULL, shape TEXT NOT NULL, cache_schema_version INTEGER \
           NOT NULL, updated_at TEXT, PRIMARY KEY (file_path, alias))";
        exec
          "CREATE TABLE block_results (id INTEGER PRIMARY KEY AUTOINCREMENT, \
           file_path TEXT, block_hash TEXT, alias TEXT, status TEXT, response \
           TEXT, elapsed_ms INTEGER, total_rows INTEGER, executed_at TEXT)";
        (path, exec)
  in
  (* temp vault with an active env: BASE_URL in [vars], API_TOKEN in
     [secrets], LOCAL_URL via the .local.toml override *)
  let write_file path contents =
    let oc = open_out path in
    output_string oc contents;
    close_out oc
  in
  let vault_root = Filename.temp_file "httui-lsp-vault" "" in
  Sys.remove vault_root;
  Unix.mkdir vault_root 0o755;
  Unix.mkdir (Filename.concat vault_root "envs") 0o755;
  write_file
    (Filename.concat vault_root "envs/dev.toml")
    "version = \"1\"\n\n\
     [vars]\n\
     BASE_URL = \"https://api.example.com\"\n\n\
     [secrets]\n\
     API_TOKEN = \"{{keychain}}\"\n";
  write_file
    (Filename.concat vault_root "envs/dev.local.toml")
    "[vars]\nLOCAL_URL = \"http://localhost\"\n";
  write_file
    (Filename.concat vault_root "envs/staging.toml")
    "[vars]\nSTAGING_ONLY = \"x\"\n";
  let cfg_root = Filename.temp_file "httui-lsp-cfg" "" in
  Sys.remove cfg_root;
  Unix.mkdir cfg_root 0o755;
  Unix.mkdir (Filename.concat cfg_root "httui") 0o755;
  write_file
    (Filename.concat cfg_root "httui/user.toml")
    (Printf.sprintf "[active_envs]\n\"%s\" = \"dev\"\n"
       (String.map (fun c -> if c = '\\' then '/' else c) vault_root));
  let c3 =
    spawn_server ~args:[ "--db"; db_path ]
      ~env_extra:[ ("XDG_CONFIG_HOME", cfg_root) ]
      ()
  in
  send_to c3
    (req 1 "initialize"
       ~params:
         (`Assoc
            [
              ("processId", `Null);
              ("rootUri", `Null);
              ("capabilities", `Assoc []);
            ]));
  let _ = recv_from c3 in
  send_to c3 (notif "initialized" ~params:(`Assoc []));
  let vault_uri =
    (* well-formed file URI from a platform path: forward slashes and a
       leading slash before Windows drive letters *)
    let p = String.map (fun c -> if c = '\\' then '/' else c) vault_root in
    let p = if String.length p > 0 && p.[0] = '/' then p else "/" ^ p in
    "file://" ^ p ^ "/t.md"
  in
  let vault_doc = `Assoc [ ("uri", `String vault_uri) ] in
  send_to c3
    (notif "textDocument/didOpen"
       ~params:
         (`Assoc
            [
              ( "textDocument",
                `Assoc
                  [
                    ("uri", `String vault_uri);
                    ("languageId", `String "markdown");
                    ("version", `Int 1);
                    ("text", `String doc_bad);
                  ] );
            ]));
  let _ = recv_from c3 in
  send_to c3
    (req 2 "textDocument/completion"
       ~params:
         (`Assoc
            [
              ("textDocument", vault_doc);
              ("position", `Assoc [ ("line", `Int 7); ("character", `Int 35) ]);
            ]));
  let comp3 = recv_from c3 in
  let comp3_labels =
    match member "result" comp3 with
    | Some (`List items) -> List.filter_map (fun i -> member "label" i) items
    | _ -> []
  in
  check "completion includes env keys from the vault files"
    (List.mem (`String "BASE_URL") comp3_labels
    && List.mem (`String "API_TOKEN") comp3_labels
    && List.mem (`String "req1") comp3_labels);
  check "local override keys are merged in"
    (List.mem (`String "LOCAL_URL") comp3_labels);
  check "inactive env keys stay out"
    (not (List.mem (`String "STAGING_ONLY") comp3_labels));
  check "secret env key is marked in detail"
    (match member "result" comp3 with
    | Some (`List items) ->
        List.exists
          (fun i ->
            member "label" i = Some (`String "API_TOKEN")
            && member "detail" i
               = Some (`String "environment variable (secret)"))
          items
    | _ -> false);

  (* --- typed refs: a block run lands a shape, httui/refresh republishes ---
     the row is keyed vault-relative (one of the two writer conventions);
     the server matches it against the URI's absolute path by suffix *)
  db_exec
    "INSERT INTO block_schema_cache VALUES ('t.md', 'req1', \
     '{\"body\":{\"id\":\"number\",\"name\":\"string\"}}', 1, '')";
  send_to c3 (notif "httui/refresh");
  let rdiag = recv_from c3 in
  check "refresh republishes diagnostics"
    (member "method" rdiag = Some (`String "textDocument/publishDiagnostics"));
  let rdiags =
    match Option.bind (member "params" rdiag) (member "diagnostics") with
    | Some (`List l) -> l
    | _ -> []
  in
  (* doc_bad's [{{req1.body.id}}] skips the [response] envelope segment;
     the fresh shape confirms the path resolves under it *)
  check "shape keeps one warning next to the ghost error"
    (List.length rdiags = 2);
  check "the shape-backed warning says how to write the ref"
    (List.exists
       (fun d ->
         member "severity" d = Some (`Int 2)
         &&
         match member "message" d with
         | Some (`String m) ->
             contains m "Missing `response`: use {{req1.response.body.id}}"
         | _ -> false)
       rdiags);

  (* a correct path is quiet; an open path completes with typed fields *)
  let doc_typed =
    "# nota\n\n\
     ```http alias=req1\n\
     GET https://api.example.com/users\n\
     ```\n\n\
     ```http alias=req2\n\
     GET https://x.dev/{{req1.response.body.id}}?n={{req1.response.\n\
     ```\n"
  in
  send_to c3
    (notif "textDocument/didChange"
       ~params:
         (`Assoc
            [
              ( "textDocument",
                `Assoc [ ("uri", `String vault_uri); ("version", `Int 2) ] );
              ( "contentChanges",
                `List [ `Assoc [ ("text", `String doc_typed) ] ] );
            ]));
  let tdiag = recv_from c3 in
  check "valid typed path publishes no diagnostics"
    (Option.bind (member "params" tdiag) (member "diagnostics")
    = Some (`List []));
  send_to c3
    (req 3 "textDocument/completion"
       ~params:
         (`Assoc
            [
              ("textDocument", vault_doc);
              ("position", `Assoc [ ("line", `Int 7); ("character", `Int 62) ]);
            ]));
  let comp4 = recv_from c3 in
  check "path completion offers shape fields with type detail"
    (match member "result" comp4 with
    | Some (`List [ item ]) ->
        member "label" item = Some (`String "body")
        && member "detail" item = Some (`String "object")
        && member "kind" item = Some (`Int 5)
    | _ -> false);
  send_to c3
    (req 4 "textDocument/hover"
       ~params:
         (`Assoc
            [
              ("textDocument", vault_doc);
              ("position", `Assoc [ ("line", `Int 7); ("character", `Int 39) ]);
            ]));
  let hov4 = recv_from c3 in
  check "hover on a typed leaf shows the field type"
    (match
       Option.bind
         (Option.bind (member "result" hov4) (member "contents"))
         (member "value")
     with
    | Some (`String v) -> contains v "number"
    | _ -> false);

  (* a successful run lands a response row; hover then previews the value *)
  db_exec
    "INSERT INTO block_results (file_path, block_hash, alias, status, \
     response) VALUES ('t.md', 'h1', 'req1', 'success', \
     '{\"body\":{\"id\":42,\"name\":\"ana\"}}')";
  send_to c3
    (req 5 "textDocument/hover"
       ~params:
         (`Assoc
            [
              ("textDocument", vault_doc);
              ("position", `Assoc [ ("line", `Int 7); ("character", `Int 39) ]);
            ]));
  let hov5 = recv_from c3 in
  check "hover previews the last value"
    (match
       Option.bind
         (Option.bind (member "result" hov5) (member "contents"))
         (member "value")
     with
    | Some (`String v) -> contains v "last value: `42`"
    | _ -> false);

  (* --- semantic tokens: full + delta --- *)
  (* drain notifications (e.g. publishDiagnostics) until the response for
     [rid] arrives *)
  let rec recv_result client rid =
    let m = recv_from client in
    if member "id" m = Some (`Int rid) then m else recv_result client rid
  in
  let result_id_of m = Option.bind (member "result" m) (member "resultId") in
  send_to c3
    (req 6 "textDocument/semanticTokens/full"
       ~params:(`Assoc [ ("textDocument", vault_doc) ]));
  let full = recv_result c3 6 in
  let full_data =
    match Option.bind (member "result" full) (member "data") with
    | Some (`List l) -> l
    | _ -> []
  in
  check "semanticTokens/full returns a resultId and data"
    (result_id_of full <> None && List.length full_data > 0);
  let rid_full =
    match result_id_of full with Some (`String s) -> s | _ -> ""
  in

  (* delta with no document change since the full → empty edit list *)
  send_to c3
    (req 7 "textDocument/semanticTokens/full/delta"
       ~params:
         (`Assoc
            [
              ("textDocument", vault_doc); ("previousResultId", `String rid_full);
            ]));
  let delta_same = recv_result c3 7 in
  check "delta with no change returns empty edits"
    (match Option.bind (member "result" delta_same) (member "edits") with
    | Some (`List []) -> true
    | _ -> false);
  let rid_same =
    match result_id_of delta_same with Some (`String s) -> s | _ -> ""
  in

  (* edit the doc, then delta against the last resultId → a real edit list
     (the delta path, not the full fallback) *)
  (* the new Authorization header adds header-name/value + env-ref tokens,
     so the token stream genuinely differs (a URL-only edit would not —
     the URL is not a semantic token) *)
  let edited =
    "# nota\n\n\
     ```http alias=req1\n\
     GET https://api.example.com/users\n\
     Authorization: Bearer {{TOKEN}}\n\
     ```\n\n\
     ```http alias=req2\n\
     GET https://x.dev/{{req1.response.body.id}}\n\
     ```\n"
  in
  send_to c3
    (notif "textDocument/didChange"
       ~params:
         (`Assoc
            [
              ( "textDocument",
                `Assoc [ ("uri", `String vault_uri); ("version", `Int 3) ] );
              ("contentChanges", `List [ `Assoc [ ("text", `String edited) ] ]);
            ]));
  let _ = recv_from c3 in
  send_to c3
    (req 8 "textDocument/semanticTokens/full/delta"
       ~params:
         (`Assoc
            [
              ("textDocument", vault_doc); ("previousResultId", `String rid_same);
            ]));
  let delta_edit = recv_result c3 8 in
  check "delta after an edit returns a non-empty edit list"
    (match Option.bind (member "result" delta_edit) (member "edits") with
    | Some (`List (_ :: _)) -> true
    | _ -> false);

  (* --- cancellation: a cancel observed before the request is honored --- *)
  send_to c3 (notif "$/cancelRequest" ~params:(`Assoc [ ("id", `Int 77) ]));
  send_to c3
    (req 77 "textDocument/semanticTokens/full"
       ~params:(`Assoc [ ("textDocument", vault_doc) ]));
  let cancelled = recv_result c3 77 in
  check "cancelled request answers with an error, no result"
    (member "result" cancelled = None && member "error" cancelled <> None);
  (* a normal request afterwards is unaffected (no cancel bleed) *)
  send_to c3
    (req 78 "textDocument/semanticTokens/full"
       ~params:(`Assoc [ ("textDocument", vault_doc) ]));
  let after_cancel = recv_result c3 78 in
  check "request after a cancel still succeeds"
    (member "result" after_cancel <> None);

  (* --- db blocks keyed by connection=, bare db and shell blocks --- the
     schema cache mirrors the app's table; the fence names the connection in
     a different case than the cache row, as a hand-typed fence may *)
  db_exec
    "CREATE TABLE schema_cache (id INTEGER PRIMARY KEY AUTOINCREMENT, \
     connection_id TEXT NOT NULL, table_name TEXT NOT NULL, column_name TEXT \
     NOT NULL, data_type TEXT, cached_at TEXT NOT NULL DEFAULT \
     (datetime('now')), schema_name TEXT)";
  db_exec
    "INSERT INTO schema_cache (connection_id, schema_name, table_name, \
     column_name, data_type) VALUES ('prod', 'public', 'users', 'id', \
     'integer'), ('prod', 'public', 'users', 'email', 'text'), ('prod', \
     'public', 'orders', 'total', 'numeric'), ('other', 'public', 'ghosts', \
     'boo', 'text')";
  let blocks_doc =
    "# sql\n\n\
     ```db-postgres alias=q connection=PROD\n\
     SELECT * FROM users u WHERE u.\n\
     ```\n\n\
     ```shell alias=hi\n\
     echo {{q.response.rows}} {{nope.x}} {{\n\
     ```\n\n\
     ```db alias=b\n\
     SELECT {{hi.stdout}} FROM {{\n\
     ```\n"
  in
  send_to c3
    (notif "textDocument/didChange"
       ~params:
         (`Assoc
            [
              ( "textDocument",
                `Assoc [ ("uri", `String vault_uri); ("version", `Int 4) ] );
              ( "contentChanges",
                `List [ `Assoc [ ("text", `String blocks_doc) ] ] );
            ]));
  let bdiag = recv_from c3 in
  let bdiags =
    match Option.bind (member "params" bdiag) (member "diagnostics") with
    | Some (`List l) -> l
    | _ -> []
  in
  check "shell and bare db refs: only the unknown alias in the shell is flagged"
    (match bdiags with
    | [ d ] -> (
        (match member "message" d with
          | Some (`String m) -> contains m "nope"
          | _ -> false)
        &&
        match Option.bind (member "range" d) (member "start") with
        | Some s -> member "line" s = Some (`Int 7)
        | None -> false)
    | _ -> false);
  let complete_at rid line character =
    send_to c3
      (req rid "textDocument/completion"
         ~params:
           (`Assoc
              [
                ("textDocument", vault_doc);
                ( "position",
                  `Assoc [ ("line", `Int line); ("character", `Int character) ]
                );
              ]));
    match member "result" (recv_result c3 rid) with
    | Some (`List items) -> items
    | _ -> []
  in
  let label_of i =
    match member "label" i with Some (`String s) -> s | _ -> ""
  in
  let alias_cols = complete_at 80 3 30 in
  check "alias-dot in a db block offers that table's columns as fields"
    (List.sort compare (List.map label_of alias_cols) = [ "email"; "id" ]
    && List.for_all (fun i -> member "kind" i = Some (`Int 5)) alias_cols);
  let table_slot = complete_at 81 3 14 in
  check "a table slot offers the connection's tables and the keywords"
    (List.exists
       (fun i -> label_of i = "users" && member "kind" i = Some (`Int 7))
       table_slot
    && List.exists
         (fun i -> label_of i = "SELECT" && member "kind" i = Some (`Int 14))
         table_slot
    && not (List.exists (fun i -> label_of i = "ghosts") table_slot));
  check "Postgres functions are offered in a db-postgres block"
    (List.exists
       (fun i -> label_of i = "DATE_TRUNC" && member "kind" i = Some (`Int 3))
       table_slot);
  let in_shell = complete_at 82 7 38 in
  check "ref completion inside a shell command offers the db alias above"
    (List.exists
       (fun i ->
         label_of i = "q"
         && member "detail" i
            = Some
                (`String "block alias \xc2\xb7 db-postgres \xc2\xb7 no result"))
       in_shell);
  let in_bare_db = complete_at 83 11 28 in
  check "a ref inside a bare db block offers aliases, not SQL"
    (List.exists (fun i -> label_of i = "hi") in_bare_db
    && not (List.exists (fun i -> label_of i = "SELECT") in_bare_db));
  check "a shell alias completes its result fields before any recorded run"
    (List.exists
       (fun i ->
         label_of i = "stdout"
         && member "kind" i = Some (`Int 5)
         && member "detail" i = Some (`String "string"))
       (complete_at 84 11 12));
  send_to c3
    (req 85 "textDocument/hover"
       ~params:
         (`Assoc
            [
              ("textDocument", vault_doc);
              ("position", `Assoc [ ("line", `Int 11); ("character", `Int 10) ]);
            ]));
  check "hover on a shell alias inside a bare db block names its fence"
    (match
       Option.bind
         (Option.bind (member "result" (recv_result c3 85)) (member "contents"))
         (member "value")
     with
    | Some (`String v) -> contains v "shell"
    | _ -> false);

  (* --- env hover: the active env's name and a [vars] value; secrets and
     inactive envs never show a value --- *)
  let env_uri =
    String.sub vault_uri 0 (String.length vault_uri - String.length "t.md")
    ^ "env.md"
  in
  send_to c3
    (notif "textDocument/didOpen"
       ~params:
         (`Assoc
            [
              ( "textDocument",
                `Assoc
                  [
                    ("uri", `String env_uri);
                    ("languageId", `String "markdown");
                    ("version", `Int 1);
                    ( "text",
                      `String
                        "```http alias=e\n\
                         GET {{BASE_URL}}/{{LOCAL_URL}}?t={{API_TOKEN}}\n\
                         ```\n" );
                  ] );
            ]));
  let env_hover id character =
    send_to c3
      (req id "textDocument/hover"
         ~params:
           (`Assoc
              [
                ("textDocument", `Assoc [ ("uri", `String env_uri) ]);
                ( "position",
                  `Assoc [ ("line", `Int 1); ("character", `Int character) ] );
              ]));
    match
      Option.bind
        (Option.bind (member "result" (recv_result c3 id)) (member "contents"))
        (member "value")
    with
    | Some (`String v) -> v
    | _ -> ""
  in
  let base = env_hover 86 7 in
  check "env hover shows the var's value and its env"
    (contains base "`https://api.example.com`" && contains base "`dev`");
  check "env hover takes a value from the .local.toml override"
    (contains (env_hover 87 20) "`http://localhost`");
  let secret = env_hover 88 36 in
  check "env hover never shows a secret's value"
    (contains secret "secret" && not (contains secret "keychain"));

  (* --- helpers for the documents below: open a vault doc, hover and
     complete in it --- *)
  let doc_uri name =
    String.sub vault_uri 0 (String.length vault_uri - String.length "t.md")
    ^ name
  in
  let open_doc ?(version = 1) name text =
    send_to c3
      (notif
         (if version = 1 then "textDocument/didOpen"
          else "textDocument/didChange")
         ~params:
           (`Assoc
              (if version = 1 then
                 [
                   ( "textDocument",
                     `Assoc
                       [
                         ("uri", `String (doc_uri name));
                         ("languageId", `String "markdown");
                         ("version", `Int 1);
                         ("text", `String text);
                       ] );
                 ]
               else
                 [
                   ( "textDocument",
                     `Assoc
                       [
                         ("uri", `String (doc_uri name));
                         ("version", `Int version);
                       ] );
                   ( "contentChanges",
                     `List [ `Assoc [ ("text", `String text) ] ] );
                 ])));
    (* the publishDiagnostics answer *)
    match
      Option.bind (member "params" (recv_from c3)) (member "diagnostics")
    with
    | Some (`List l) -> l
    | _ -> []
  in
  let at name id method_ line character =
    send_to c3
      (req id method_
         ~params:
           (`Assoc
              [
                ("textDocument", `Assoc [ ("uri", `String (doc_uri name)) ]);
                ( "position",
                  `Assoc [ ("line", `Int line); ("character", `Int character) ]
                );
              ]));
    member "result" (recv_result c3 id)
  in
  let hover_text name id line character =
    match
      Option.bind
        (Option.bind
           (at name id "textDocument/hover" line character)
           (member "contents"))
        (member "value")
    with
    | Some (`String v) -> v
    | _ -> ""
  in

  (* --- value previews keep UTF-8 text --- *)
  db_exec
    "INSERT INTO block_schema_cache VALUES ('utf.md', 'who', \
     '{\"body\":{\"name\":\"string\"}}', 1, '')";
  db_exec
    "INSERT INTO block_results (file_path, block_hash, alias, status, \
     response) VALUES ('utf.md', 'h', 'who', 'success', \
     '{\"body\":{\"name\":\"Jos\xc3\xa9\"}}')";
  let _ =
    open_doc "utf.md"
      "```http alias=who\n\
       GET /u\n\
       ```\n\n\
       ```http alias=x\n\
       GET /{{who.response.body.name}}\n\
       ```\n"
  in
  check "hover shows a non-ASCII value as text"
    (contains (hover_text "utf.md" 100 5 27) "`\"Jos\xc3\xa9\"`");

  (* --- a re-run updates its old row in place: the latest execution wins
     over the highest row id --- *)
  db_exec
    "INSERT INTO block_schema_cache VALUES ('rerun.md', 'r', \
     '{\"body\":{\"n\":\"number\"}}', 1, '')";
  db_exec
    "INSERT INTO block_results (file_path, block_hash, alias, status, \
     response, executed_at) VALUES ('rerun.md', 'old-content', 'r', 'success', \
     '{\"body\":{\"n\":2}}', '2026-01-02 10:00:00'), ('rerun.md', \
     'new-content', 'r', 'success', '{\"body\":{\"n\":1}}', '2026-01-01 \
     10:00:00')";
  let _ =
    open_doc "rerun.md"
      "```http alias=r\n\
       GET /u\n\
       ```\n\n\
       ```http alias=x\n\
       GET /{{r.response.body.n}}\n\
       ```\n"
  in
  check "hover shows the value of the latest execution"
    (contains (hover_text "rerun.md" 101 5 24) "last value: `2`");

  (* --- stored rows match the exact vault-relative path: a root api.md
     never leaks its aliases into team/api.md; the absolute form still
     matches --- *)
  let shape_row file alias =
    db_exec
      (Printf.sprintf
         "INSERT INTO block_schema_cache VALUES ('%s', '%s', \
          '{\"body\":{\"id\":\"number\"}}', 1, '')"
         file alias)
  in
  shape_row "api.md" "leak";
  shape_row "team/api.md" "own";
  shape_row
    (String.map (fun c -> if c = '\\' then '/' else c) vault_root
    ^ "/team/api.md")
    "abs";
  let match_diags =
    open_doc "team/api.md"
      "```http alias=leak\n\
       GET /a\n\
       ```\n\n\
       ```http alias=own\n\
       GET /b\n\
       ```\n\n\
       ```http alias=abs\n\
       GET /c\n\
       ```\n\n\
       ```http alias=x\n\
       GET \
       /{{leak.response.body.nope}}/{{own.response.body.nope}}/{{abs.response.body.nope}}\n\
       ```\n"
  in
  let messages =
    List.filter_map
      (fun d ->
        match member "message" d with Some (`String m) -> Some m | _ -> None)
      match_diags
  in
  check "a relative row matches its own vault-relative path"
    (List.exists (fun m -> contains m "'own.") messages);
  check "an absolute row still matches"
    (List.exists (fun m -> contains m "'abs.") messages);
  check "a row of another file with the same name does not leak"
    ((not (List.exists (fun m -> contains m "'leak.") messages))
    && List.length messages = 2);

  (* --- results without a shape: runs stored before shapes existed and
     failed shell runs still type, hover and complete --- *)
  db_exec
    "INSERT INTO block_results (file_path, block_hash, alias, status, \
     response) VALUES ('noshape.md', 'h1', 'legacy', 'success', \
     '{\"body\":{\"id\":7}}'), ('noshape.md', 'h2', 'sh', 'error', \
     '{\"stdout\":\"\",\"stderr\":\"boom\",\"exit_code\":1}')";
  let noshape_diags =
    open_doc "noshape.md"
      "```http alias=legacy\n\
       GET /u\n\
       ```\n\n\
       ```shell alias=sh\n\
       false\n\
       ```\n\n\
       ```http alias=x\n\
       GET \
       /{{legacy.response.body.id}}/{{sh.stderr}}/{{legacy.response.body.nme}}\n\
       GET /{{legacy.response.body.\n\
       ```\n"
  in
  check "a result without a shape still flags a missing field"
    (match noshape_diags with
    | [ d ] -> (
        match member "message" d with
        | Some (`String m) -> contains m "'nme'"
        | _ -> false)
    | _ -> false);
  let legacy_hover = hover_text "noshape.md" 102 9 29 in
  check "a result without a shape hovers with its type and value"
    (contains legacy_hover "`number`" && contains legacy_hover "last value: `7`");
  check "a failed shell run hovers with its output"
    (contains (hover_text "noshape.md" 103 9 43) "`\"boom\"`");
  check "a result without a shape completes its fields"
    (match at "noshape.md" 104 "textDocument/completion" 10 29 with
    | Some (`List [ item ]) -> member "label" item = Some (`String "id")
    | _ -> false);

  (* --- arrays in ref paths complete with dot indices --- *)
  db_exec
    "INSERT INTO block_schema_cache VALUES ('arr.md', 'list', \
     '{\"body\":{\"items\":[{\"sku\":\"string\"}]}}', 1, '')";
  db_exec
    "INSERT INTO block_results (file_path, block_hash, alias, status, \
     response) VALUES ('arr.md', 'h', 'list', 'success', \
     '{\"body\":{\"items\":[{\"sku\":\"a\"},{\"sku\":\"b\"}]}}')";
  let _ =
    open_doc "arr.md"
      "```http alias=list\n\
       GET /u\n\
       ```\n\n\
       ```http alias=x\n\
       GET /{{list.response.body.items.\n\
       ```\n"
  in
  check "an array level completes its indices, not the element's fields"
    (match at "arr.md" 105 "textDocument/completion" 5 32 with
    | Some (`List items) ->
        List.map (fun i -> member "label" i) items
        = [ Some (`String "0"); Some (`String "1") ]
        && List.for_all (fun i -> member "kind" i = Some (`Int 5)) items
        && member "sortText" (List.hd items) = Some (`String "000000")
    | _ -> false);

  (* --- completion details preview the stored value; alias items say
     whether the block has a result --- *)
  let _ =
    open_doc ~version:2 "arr.md"
      "```http alias=list\n\
       GET /u\n\
       ```\n\n\
       ```http alias=idle\n\
       GET /v\n\
       ```\n\n\
       ```http alias=x\n\
       GET /{{list.response.body.items.\n\
       GET /{{list.response.body.items.1.\n\
       GET /{{\n\
       ```\n"
  in
  let details_at id line character =
    match at "arr.md" id "textDocument/completion" line character with
    | Some (`List items) ->
        List.map
          (fun i ->
            match (member "label" i, member "detail" i) with
            | Some (`String l), Some (`String d) -> (l, d)
            | _ -> ("", ""))
          items
    | _ -> []
  in
  check "index items preview each element"
    (details_at 106 9 32 = [ ("0", "{1 key}"); ("1", "{1 key}") ]);
  check "field items preview their last value"
    (details_at 107 10 34 = [ ("sku", "\"b\"") ]);
  let alias_details = details_at 108 11 7 in
  check "alias items say whether the block has a result"
    (List.assoc_opt "list" alias_details
     = Some "block alias \xc2\xb7 http \xc2\xb7 cached"
    && List.assoc_opt "idle" alias_details
       = Some "block alias \xc2\xb7 http \xc2\xb7 no result");

  (* --- a legacy connection_id= fence completes the connection's schema --- *)
  let _ =
    open_doc "legacy.md"
      "```db-postgres alias=q connection_id=prod\n\
       SELECT * FROM users u WHERE u.\n\
       ```\n"
  in
  check "a legacy connection_id= fence completes its connection's columns"
    (match at "legacy.md" 109 "textDocument/completion" 1 30 with
    | Some (`List items) ->
        List.sort compare
          (List.filter_map
             (fun i ->
               match member "label" i with
               | Some (`String l) -> Some l
               | _ -> None)
             items)
        = [ "email"; "id" ]
    | _ -> false);

  (* --- an unknown bare key is flagged while an environment is active --- *)
  let unknown_diags =
    open_doc "unknown.md" "```http alias=u\nGET {{BASE_URL}}/{{NOPE}}\n```\n"
  in
  check "an unknown variable is a warning under an active environment"
    (match unknown_diags with
    | [ d ] -> (
        member "severity" d = Some (`Int 2)
        &&
        match member "message" d with
        | Some (`String m) -> contains m "Unknown variable 'NOPE'"
        | _ -> false)
    | _ -> false);

  (* --- JSON bodies, query lines and comments carry semantic tokens, on
     standard types (this client announced none) --- *)
  let tok_text =
    "```http alias=j\n\
     POST /x\n\
     &size=10\n\
     # note\n\n\
     {\"k\": 1, \"b\": true}\n\
     ```\n"
  in
  let _ = open_doc "tokens.md" tok_text in
  send_to c3
    (req 110 "textDocument/semanticTokens/full"
       ~params:
         (`Assoc
            [
              ("textDocument", `Assoc [ ("uri", `String (doc_uri "tokens.md")) ]);
            ]));
  let legend =
    [|
      "comment";
      "keyword";
      "number";
      "operator";
      "parameter";
      "property";
      "string";
      "variable";
      "namespace";
    |]
  in
  (* decode the delta stream into (line, char, length, type) *)
  let decoded =
    match
      Option.bind (member "result" (recv_result c3 110)) (member "data")
    with
    | Some (`List l) ->
        let ints = List.map (function `Int i -> i | _ -> -1) l in
        let rec go line ch = function
          | dl :: dc :: len :: ty :: _mods :: rest ->
              let line = line + dl in
              let ch = if dl = 0 then ch + dc else dc in
              (line, ch, len, legend.(ty)) :: go line ch rest
          | _ -> []
        in
        go 0 0 ints
    | _ -> []
  in
  check "a query line's key is a property and its value a string"
    (List.mem (2, 1, 4, "property") decoded
    && List.mem (2, 6, 2, "string") decoded
    && List.mem (2, 0, 1, "operator") decoded);
  check "a # line is a comment" (List.mem (3, 0, 6, "comment") decoded);
  check "a JSON body is highlighted"
    (List.mem (5, 1, 3, "property") decoded
    && List.mem (5, 6, 1, "number") decoded
    && List.mem (5, 14, 4, "keyword") decoded
    && List.mem (5, 0, 1, "operator") decoded);

  (* --- refs in prose hover like refs in blocks --- *)
  let _ =
    open_doc "prose.md"
      "Base is {{BASE_URL}}.\n\n\
       ```http alias=r\n\
       GET /u\n\
       ```\n\n\
       Last n: {{r.response.body.n}}\n"
  in
  check "hover on an env var in prose shows its value"
    (contains (hover_text "prose.md" 111 0 12) "`https://api.example.com`");
  db_exec
    "INSERT INTO block_results (file_path, block_hash, alias, status, \
     response) VALUES ('prose.md', 'h', 'r', 'success', \
     '{\"body\":{\"n\":5}}')";
  check "hover on a block ref in prose shows the block's last value"
    (contains (hover_text "prose.md" 112 6 27) "last value: `5`");

  (* --- {{req.status}} on a response that has a status: the fix, never the
     envelope's "success" --- *)
  db_exec
    "INSERT INTO block_schema_cache VALUES ('resp.md', 'req', \
     '{\"status\":\"number\",\"body\":{\"id\":\"number\"}}', 1, '')";
  db_exec
    "INSERT INTO block_results (file_path, block_hash, alias, status, \
     response) VALUES ('resp.md', 'h', 'req', 'success', \
     '{\"status\":200,\"body\":{\"id\":1}}')";
  let resp_diags =
    open_doc "resp.md"
      "```http alias=req\n\
       GET /u\n\
       ```\n\n\
       ```http alias=x\n\
       GET /{{req.status}}/{{req.response.status}}\n\
       ```\n"
  in
  check "a ref without response gets one warning with the fix"
    (match resp_diags with
    | [ d ] -> (
        member "severity" d = Some (`Int 2)
        &&
        match member "message" d with
        | Some (`String m) -> contains m "use {{req.response.status}}"
        | _ -> false)
    | _ -> false);
  let short = hover_text "resp.md" 113 5 13 in
  check "hover on {{req.status}} shows the fix, not the envelope value"
    (contains short "missing `response`" && not (contains short "success"));
  check "hover on {{req.response.status}} shows the response value"
    (contains (hover_text "resp.md" 114 5 35) "last value: `200`");

  (* --- refs to blocks of other notes, read from the vault on disk --- *)
  let mkdir_p rel =
    List.fold_left
      (fun dir seg ->
        let d = Filename.concat dir seg in
        if not (Sys.file_exists d) then Unix.mkdir d 0o755;
        d)
      vault_root
      (String.split_on_char '/' rel)
    |> ignore
  in
  List.iter mkdir_p [ "notes/api"; "notes/ops"; "node_modules/pkg"; ".git" ];
  write_file
    (Filename.concat vault_root "notes/api/auth.md")
    "```http alias=login\nPOST /login\n```\n";
  write_file
    (Filename.concat vault_root "notes/ops/deploy.md")
    "```shell alias=build\nmake\n```\n";
  (* CRLF endings, as a Windows checkout writes them *)
  (let oc = open_out_bin (Filename.concat vault_root "auth.md") in
   output_string oc "# root\r\n\r\n```http alias=root_login\r\nGET /\r\n```\r\n";
   close_out oc);
  write_file (Filename.concat vault_root "node_modules/pkg/readme.md") "x\n";
  write_file (Filename.concat vault_root ".git/notes.md") "x\n";
  db_exec
    "INSERT INTO block_results (file_path, block_hash, alias, status, \
     response) VALUES ('notes/api/auth.md', 'h', 'login', 'success', \
     '{\"status\":200,\"body\":{\"token\":\"abc\"}}')";
  let xref_diags =
    open_doc "xref.md"
      "```http alias=x\n\
       GET /{{notes/api/auth.md/login.response.body.token}}\n\
       X-A: {{notes/api/nope.md/login.response}}\n\
       X-B: {{notes/api/auth.md/ghost.response}}\n\
       X-C: {{xref.md/x.response}}\n\
       X-D: {{notes/api/auth.md/login.body.token}}\n\
       X-E: {{notes/ops/deploy.md/build.stdout}}\n\
       X-F: {{auth.md/root_login.response.status}}\n\
       ```\n"
  in
  let xref_lines =
    List.filter_map
      (fun d ->
        match
          ( member "severity" d,
            Option.bind
              (Option.bind (member "range" d) (member "start"))
              (member "line") )
        with
        | Some (`Int 1), Some (`Int l) -> Some l
        | _ -> None)
      xref_diags
  in
  check "cross refs: errors for an unknown note, alias, self path, no response"
    (List.length xref_diags = 4 && List.sort compare xref_lines = [ 2; 3; 4; 5 ]);
  check "the missing response error gives the full ref"
    (List.exists
       (fun d ->
         match member "message" d with
         | Some (`String m) ->
             contains m "use {{notes/api/auth.md/login.response.body.token}}"
         | _ -> false)
       xref_diags);
  let token_hover = hover_text "xref.md" 120 1 46 in
  check "hover on another note's field shows its type and last value"
    (contains token_hover "notes/api/auth.md/login.response.body.token"
    && contains token_hover "last value: `\"abc\"`");
  check "hover on a root note's block with no result says so"
    (contains (hover_text "xref.md" 121 7 10) "no saved result yet");
  (match at "xref.md" 122 "textDocument/definition" 1 10 with
  | Some (`List [ loc ]) ->
      check "definition opens the other note at the alias declaration"
        ((match member "uri" loc with
           | Some (`String u) -> Filename.check_suffix u "/notes/api/auth.md"
           | _ -> false)
        && Option.bind (start_of loc) (member "line") = Some (`Int 0)
        && Option.bind (start_of loc) (member "character") = Some (`Int 14))
  | _ -> check "definition opens the other note at the alias declaration" false);
  send_to c3
    (req 123 "textDocument/semanticTokens/full"
       ~params:
         (`Assoc
            [
              ("textDocument", `Assoc [ ("uri", `String (doc_uri "xref.md")) ]);
            ]));
  let xref_tokens =
    match
      Option.bind (member "result" (recv_result c3 123)) (member "data")
    with
    | Some (`List l) ->
        let ints = List.map (function `Int i -> i | _ -> -1) l in
        let rec go line ch = function
          | dl :: dc :: len :: ty :: _mods :: rest ->
              let line = line + dl in
              let ch = if dl = 0 then ch + dc else dc in
              (line, ch, len, legend.(ty)) :: go line ch rest
          | _ -> []
        in
        go 0 0 ints
    | _ -> []
  in
  check "the note path is a namespace token for a client without httui.note"
    (List.mem (1, 7, 17, "namespace") xref_tokens
    && List.mem (1, 25, 5, "variable") xref_tokens);
  let _ =
    open_doc ~version:2 "xref.md"
      "```http alias=x\n\
       A {{\n\
       B {{notes/\n\
       C {{notes/api/auth.md/\n\
       D {{notes/api/auth.md/login.response.body.\n\
       ```\n"
  in
  let items_at id line character =
    match at "xref.md" id "textDocument/completion" line character with
    | Some (`List items) -> items
    | _ -> []
  in
  let str k i = match member k i with Some (`String v) -> v | _ -> "" in
  let top = items_at 124 1 4 in
  check "an open ref offers the vault's top-level notes and folders"
    (List.exists
       (fun i ->
         str "label" i = "auth.md"
         && member "kind" i = Some (`Int 17)
         && str "insertText" i = "auth.md/")
       top
    && List.exists
         (fun i ->
           str "label" i = "notes"
           && member "kind" i = Some (`Int 19)
           && str "insertText" i = "notes/")
         top);
  check "hidden, heavy and note-less folders and this note are left out"
    (not
       (List.exists
          (fun i ->
            List.mem (str "label" i)
              [ "node_modules"; ".git"; "envs"; "xref.md" ])
          top));
  check "a folder path offers its subfolders"
    (List.map (str "label") (items_at 125 2 10) = [ "api"; "ops" ]);
  check "a note path offers its aliases with their block type"
    (match items_at 126 3 22 with
    | [ i ] ->
        str "label" i = "login"
        && str "detail" i = "block alias \xc2\xb7 http \xc2\xb7 cached"
    | _ -> false);
  check "fields of another note's result complete with their value"
    (match items_at 127 4 42 with
    | [ i ] -> str "label" i = "token" && str "detail" i = "\"abc\""
    | _ -> false);

  send_to c3 (req 9 "shutdown");
  let _ = recv_result c3 9 in
  send_to c3 (notif "exit");
  (* --- fourth client: the client's rootUri is the vault root, even
     without any vault marker on disk --- *)
  let plain_root = Filename.temp_file "httui-lsp-plain" "" in
  Sys.remove plain_root;
  Unix.mkdir plain_root 0o755;
  let plain_root_fwd =
    String.map (fun c -> if c = '\\' then '/' else c) plain_root
  in
  let plain_uri p =
    let p = if String.length p > 0 && p.[0] = '/' then p else "/" ^ p in
    "file://" ^ p
  in
  db_exec
    "INSERT INTO block_schema_cache VALUES ('n.md', 'root_only', \
     '{\"body\":{\"id\":\"number\"}}', 1, ''), ('sub/n.md', 'mine', \
     '{\"body\":{\"id\":\"number\"}}', 1, '')";
  let c4 = spawn_server ~args:[ "--db"; db_path ] () in
  send_to c4
    (req 1 "initialize"
       ~params:
         (`Assoc
            [
              ("processId", `Null);
              ("rootUri", `String (plain_uri plain_root_fwd));
              ("capabilities", `Assoc []);
            ]));
  let _ = recv_from c4 in
  send_to c4 (notif "initialized" ~params:(`Assoc []));
  send_to c4
    (notif "textDocument/didOpen"
       ~params:
         (`Assoc
            [
              ( "textDocument",
                `Assoc
                  [
                    ("uri", `String (plain_uri (plain_root_fwd ^ "/sub/n.md")));
                    ("languageId", `String "markdown");
                    ("version", `Int 1);
                    ( "text",
                      `String
                        "```http alias=root_only\n\
                         GET /a\n\
                         ```\n\n\
                         ```http alias=mine\n\
                         GET /b\n\
                         ```\n\n\
                         ```http alias=x\n\
                         GET \
                         /{{root_only.response.body.nope}}/{{mine.response.body.nope}}\n\
                         ```\n" );
                  ] );
            ]));
  let root_diags =
    match
      Option.bind (member "params" (recv_from c4)) (member "diagnostics")
    with
    | Some (`List l) -> l
    | _ -> []
  in
  check "rootUri anchors vault-relative rows without a vault marker"
    (match root_diags with
    | [ d ] -> (
        match member "message" d with
        | Some (`String m) -> contains m "'mine."
        | _ -> false)
    | _ -> false);
  send_to c4 (req 9 "shutdown");
  let _ = recv_from c4 in
  send_to c4 (notif "exit");

  (* --- fifth client: a Windows-style root. File URIs lower-case the drive
     letter, while writers store "C:\\..." or "C:/..." --- *)
  db_exec
    "INSERT INTO block_schema_cache VALUES ('C:\\fake\\vault\\team\\win.md', \
     'winabs', '{\"body\":{\"id\":\"number\"}}', 1, ''), ('team\\win.md', \
     'winrel', '{\"body\":{\"id\":\"number\"}}', 1, ''), ('win.md', 'winleak', \
     '{\"body\":{\"id\":\"number\"}}', 1, '')";
  let c5 = spawn_server ~args:[ "--db"; db_path ] () in
  send_to c5
    (req 1 "initialize"
       ~params:
         (`Assoc
            [
              ("processId", `Null);
              ("rootUri", `String "file:///C:/fake/vault");
              ("capabilities", `Assoc []);
            ]));
  let _ = recv_from c5 in
  send_to c5 (notif "initialized" ~params:(`Assoc []));
  send_to c5
    (notif "textDocument/didOpen"
       ~params:
         (`Assoc
            [
              ( "textDocument",
                `Assoc
                  [
                    ("uri", `String "file:///C:/fake/vault/team/win.md");
                    ("languageId", `String "markdown");
                    ("version", `Int 1);
                    ( "text",
                      `String
                        "```http alias=winabs\n\
                         GET /a\n\
                         ```\n\n\
                         ```http alias=winrel\n\
                         GET /b\n\
                         ```\n\n\
                         ```http alias=winleak\n\
                         GET /c\n\
                         ```\n\n\
                         ```http alias=x\n\
                         GET \
                         /{{winabs.response.body.nope}}/{{winrel.response.body.nope}}/{{winleak.response.body.nope}}\n\
                         ```\n" );
                  ] );
            ]));
  let win_messages =
    match
      Option.bind (member "params" (recv_from c5)) (member "diagnostics")
    with
    | Some (`List l) ->
        List.filter_map
          (fun d ->
            match member "message" d with
            | Some (`String m) -> Some m
            | _ -> None)
          l
    | _ -> []
  in
  check "Windows paths: an absolute row matches across drive case"
    (List.exists (fun m -> contains m "'winabs.") win_messages);
  check "Windows paths: a backslash relative row matches"
    (List.exists (fun m -> contains m "'winrel.") win_messages);
  check "Windows paths: a same-named row of another file does not leak"
    ((not (List.exists (fun m -> contains m "'winleak.") win_messages))
    && List.length win_messages = 2);
  send_to c5 (req 9 "shutdown");
  let _ = recv_from c5 in
  send_to c5 (notif "exit");

  (* best effort: on Windows the server may still hold the file *)
  (try Sys.remove db_path with Sys_error _ -> ());

  if !failures > 0 then exit 1
