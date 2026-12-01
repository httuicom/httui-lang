let failures = ref 0

let check name cond =
  if cond then Printf.printf "ok - %s\n" name
  else begin
    incr failures;
    Printf.printf "FAIL - %s\n" name
  end

let doc =
  String.concat "\n"
    [
      "# nota";
      "";
      "```http alias=req1";
      "GET https://api.example.com/users";
      "```";
      "";
      "```http alias=req2";
      "GET https://x.dev/{{ghost.id}}?u={{req1.body.id}}&t={{TOKEN}}";
      "```";
      "";
    ]

let blocks = Httui_lang.Fence_scanner.scan doc

let () =
  (* --- fence scanner --- *)
  check "scan finds two blocks" (List.length blocks = 2);
  let b1 = List.nth blocks 0 and b2 = List.nth blocks 1 in
  check "first block lang" (b1.Httui_lang.Block.lang = "http");
  check "first block alias" (b1.alias = Some "req1");
  check "first block open line" (b1.open_line = 2);
  check "first block content"
    (b1.content = "GET https://api.example.com/users\n");
  check "content offset points at content"
    (String.sub doc b1.content_offset 3 = "GET");
  check "second block alias" (b2.alias = Some "req2");
  check "executable detection http" (Httui_lang.Block.is_executable b1);
  check "executable detection db"
    (Httui_lang.Block.is_executable { b1 with lang = "db-postgres" });
  check "non-executable json"
    (not (Httui_lang.Block.is_executable { b1 with lang = "json" }));
  check "executable detection bare db"
    (Httui_lang.Block.is_executable { b1 with lang = "db" });
  check "executable detection shell"
    (Httui_lang.Block.is_executable { b1 with lang = "shell" });
  let first_block d = List.hd (Httui_lang.Fence_scanner.scan d) in
  let conn d = Httui_lang.Block.connection_id (first_block d) in
  check "info pairs are parsed in order"
    ((first_block
        "```db-postgres alias=q connection=prod limit=5\nSELECT 1\n```\n")
       .info
    = [ ("alias", "q"); ("connection", "prod"); ("limit", "5") ]);
  check "connection= names the connection"
    (conn "```db-postgres alias=q connection=prod\nSELECT 1\n```\n"
    = Some "prod");
  check "a bare db block names its connection the same way"
    (conn "```db connection=dev\nSELECT 1\n```\n" = Some "dev");
  check "a dialect suffix is not a connection"
    (conn "```db-postgres alias=q\nSELECT 1\n```\n" = None);
  check "a legacy non-dialect suffix is still a connection"
    (conn "```db-abc123\nSELECT 1\n```\n" = Some "abc123");
  check "a legacy connection_id= names the connection"
    (conn "```db-postgres alias=q connection_id=prod\nSELECT 1\n```\n"
    = Some "prod");
  check "connection= wins over a legacy connection_id="
    (conn "```db connection_id=old connection=new\nSELECT 1\n```\n" = Some "new");
  check "only db blocks have a connection"
    (conn "```http connection=x\nGET /\n```\n" = None);

  (* unclosed fence extends to EOF *)
  let unclosed = "```http alias=a\nGET /x\n" in
  let ub = Httui_lang.Fence_scanner.scan unclosed in
  check "unclosed fence yields block"
    (List.length ub = 1 && (List.hd ub).content = "GET /x\n");

  (* info string without alias *)
  let na = Httui_lang.Fence_scanner.scan "```http\nGET /\n```\n" in
  check "no alias parsed as None" ((List.hd na).alias = None);

  (* --- diagnostics --- *)
  let diags = Httui_lang.Analyze.diagnostics blocks in
  (* [{{req1.body.id}}] skips the canonical [response] segment *)
  let errors =
    List.filter
      (fun (d : Httui_lang.Analyze.diagnostic) ->
        d.severity = Httui_lang.Analyze.Error)
      diags
  in
  check "one error (ghost) and one warning (req1)" (List.length diags = 2);
  (match errors with
  | [ d ] ->
      check "diagnostic targets ghost"
        (String.sub doc d.start_ (d.stop_ - d.start_) = "ghost");
      check "diagnostic message mentions alias"
        (String.length d.message > 0 && String.sub d.message 0 7 = "Unknown")
  | _ -> check "diagnostic shape" false);

  (* env-style ref without path is never flagged *)
  let env_only = "```http alias=a\nGET /{{TOKEN}}\n```\n" in
  check "bare key not flagged"
    (Httui_lang.Analyze.diagnostics (Httui_lang.Fence_scanner.scan env_only)
    = []);

  (* forward reference is flagged (refs only see blocks above) *)
  let forward =
    "```http alias=a\nGET /{{b.body.id}}\n```\n\n```http alias=b\nGET /\n```\n"
  in
  check "forward ref flagged"
    (List.length
       (Httui_lang.Analyze.diagnostics (Httui_lang.Fence_scanner.scan forward))
    = 1);

  (* half-typed ref produces no diagnostics *)
  let half = "```http alias=a\nGET /{{x.\n```\n" in
  check "half-typed ref ignored"
    (Httui_lang.Analyze.diagnostics (Httui_lang.Fence_scanner.scan half) = []);

  (* refs inside non-executable fences are ignored *)
  let nonexec = "```json\n{\"x\": \"{{ghost.id}}\"}\n```\n" in
  check "non-executable block ignored"
    (Httui_lang.Analyze.diagnostics (Httui_lang.Fence_scanner.scan nonexec) = []);

  (* --- hover --- *)
  let ghost_off = b2.content_offset + 20 in
  (match Httui_lang.Analyze.hover_at blocks ~offset:ghost_off with
  | Some h ->
      check "hover on unknown alias"
        (String.length h.markdown > 0 && String.sub doc h.h_start 2 = "{{")
  | None -> check "hover on unknown alias" false);
  let canonical_doc =
    "```http alias=req1\n\
     GET /u\n\
     ```\n\n\
     ```http alias=req2\n\
     GET /{{req1.response.body.id}}\n\
     ```\n"
  in
  (match
     Httui_lang.Analyze.hover_at
       (Httui_lang.Fence_scanner.scan canonical_doc)
       ~offset:
         (String.length
            "```http alias=req1\nGET /u\n```\n\n```http alias=req2\nGET /{{r")
   with
  | Some h ->
      check "hover on declared alias mentions line"
        (String.length h.markdown > 0
        &&
        let needle = "line 1" in
        let rec has i =
          i + String.length needle <= String.length h.markdown
          && (String.sub h.markdown i (String.length needle) = needle
             || has (i + 1))
        in
        has 0)
  | None -> check "hover on declared alias mentions line" false);
  check "hover outside refs is none"
    (Httui_lang.Analyze.hover_at blocks ~offset:b2.content_offset = None);

  (* --- completion --- *)
  let after_open = b2.content_offset + 35 in
  let labels items =
    List.map (fun (i : Httui_lang.Analyze.completion_item) -> i.label) items
  in
  check "completion offers scope aliases"
    (labels (Httui_lang.Analyze.completion_at doc blocks ~offset:after_open)
    = [ "req1" ]);
  check "completion outside braces empty"
    (Httui_lang.Analyze.completion_at doc blocks ~offset:(b2.content_offset + 4)
    = []);
  let with_env =
    Httui_lang.Analyze.completion_at
      ~env_keys:[ ("BASE_URL", false); ("API_TOKEN", true) ]
      doc blocks ~offset:after_open
  in
  check "completion appends env keys"
    (labels with_env = [ "req1"; "BASE_URL"; "API_TOKEN" ]);
  check "env completion carries secret flag"
    (List.exists
       (fun (i : Httui_lang.Analyze.completion_item) ->
         i.label = "API_TOKEN" && i.is_env && i.secret)
       with_env);

  (* hover on a bare key known to the active environment *)
  let env_doc = "```http alias=a\nGET /{{API_TOKEN}}\n```\n" in
  let env_blocks = Httui_lang.Fence_scanner.scan env_doc in
  (match
     Httui_lang.Analyze.hover_at
       ~env_keys:[ ("API_TOKEN", true) ]
       env_blocks ~offset:23
   with
  | Some h ->
      check "hover marks secret env var"
        (let needle = "secret" in
         let rec has i =
           i + String.length needle <= String.length h.markdown
           && (String.sub h.markdown i (String.length needle) = needle
              || has (i + 1))
         in
         has 0)
  | None -> check "hover marks secret env var" false);

  let has hay needle =
    let n = String.length needle in
    let rec go i =
      i + n <= String.length hay && (String.sub hay i n = needle || go (i + 1))
    in
    go 0
  in
  let value_doc = "```http alias=a\nGET /{{BASE_URL}}/{{API_TOKEN}}\n```\n" in
  let value_blocks = Httui_lang.Fence_scanner.scan value_doc in
  let hover_md ?env_name ~env_values offset =
    match
      Httui_lang.Analyze.hover_at
        ~env_keys:[ ("BASE_URL", false); ("API_TOKEN", true) ]
        ?env_name ~env_values value_blocks ~offset
    with
    | Some h -> h.markdown
    | None -> ""
  in
  let with_value =
    hover_md ~env_name:"dev" ~env_values:[ ("BASE_URL", "https://x.dev") ] 23
  in
  check "env hover shows the value and the env name"
    (has with_value "`https://x.dev`" && has with_value "`dev`");
  check "env hover without a known value names the variable only"
    (let md = hover_md ~env_values:[] 23 in
     has md "BASE_URL" && not (has md "value:"));
  check "secret env hover ignores any value it is handed"
    (let md =
       hover_md ~env_name:"dev" ~env_values:[ ("API_TOKEN", "leak") ] 36
     in
     has md "secret" && not (has md "leak"));
  check "env value preview keeps one line"
    (Httui_lang.Analyze.env_value_preview "a\nb" = "a …");
  check "env value preview cuts long values on a UTF-8 boundary"
    (let v = String.make 79 'x' ^ "\xc3\xb1tail" in
     Httui_lang.Analyze.env_value_preview v
     = String.make 79 'x' ^ "\xe2\x80\xa6");

  (* a bare key that is neither an env var nor an alias in scope is
     flagged only when an environment is active *)
  let unk_doc =
    "```http alias=req1\n\
     GET /u\n\
     ```\n\n\
     ```http alias=req2\n\
     GET /{{BASE_URL}}/{{req1}}/{{GHOST}}/{{later}}\n\
     ```\n\n\
     ```http alias=later\n\
     GET /v\n\
     ```\n"
  in
  let unk_blocks = Httui_lang.Fence_scanner.scan unk_doc in
  let unk_env = [ ("BASE_URL", false) ] in
  let unk_text (d : Httui_lang.Analyze.diagnostic) =
    String.sub unk_doc d.start_ (d.stop_ - d.start_)
  in
  check "unknown variables are warnings when an environment is active"
    (match Httui_lang.Analyze.diagnostics ~env_keys:unk_env unk_blocks with
    | [ a; b ] ->
        unk_text a = "GHOST"
        && unk_text b = "later"
        && a.severity = Httui_lang.Analyze.Warning
        && has a.message "Unknown variable 'GHOST'"
    | _ -> false);
  check "bare keys are not checked without an active environment"
    (Httui_lang.Analyze.diagnostics unk_blocks = []);
  let unresolved_names toks =
    List.filter_map
      (fun (t : Httui_lang.Semantic_tokens.t) ->
        if t.unresolved then
          Some (String.sub unk_doc t.t_start (t.t_stop - t.t_start))
        else None)
      toks
  in
  check "unknown variables paint as unresolved"
    (unresolved_names
       (Httui_lang.Semantic_tokens.of_blocks ~env_keys:unk_env unk_blocks)
    = [ "GHOST"; "later" ]);
  check "bare keys never paint as unresolved without an environment"
    (unresolved_names (Httui_lang.Semantic_tokens.of_blocks unk_blocks) = []);
  check "hover names an unknown variable"
    (match
       Httui_lang.Analyze.hover_at ~env_keys:unk_env ~env_name:"dev" unk_blocks
         ~offset:
           (let rec go i =
              if String.sub unk_doc i 5 = "GHOST" then i else go (i + 1)
            in
            go 0)
     with
    | Some h -> has h.markdown "unknown variable" && has h.markdown "`dev`"
    | None -> false);

  (* --- semantic tokens --- *)
  let toks = Httui_lang.Semantic_tokens.of_blocks blocks in
  (* per block: fence lang + [alias=] info + alias declaration + method;
     plus refs in req2: ghost (1 name + 1 segment) + req1 (1 name + 2
     segments) + TOKEN (1 name) *)
  check "token count" (List.length toks = 14);
  (* the `secret` modifier marks env-var refs whose key is is_secret *)
  check "secret env var ref carries the secret modifier"
    (List.exists
       (fun (t : Httui_lang.Semantic_tokens.t) ->
         t.kind = Httui_lang.Semantic_tokens.Env_var && t.secret)
       (Httui_lang.Semantic_tokens.of_blocks
          ~env_keys:[ ("TOKEN", true) ]
          blocks));
  check "env var ref is not secret without the is_secret flag"
    (List.for_all
       (fun (t : Httui_lang.Semantic_tokens.t) -> not t.secret)
       (Httui_lang.Semantic_tokens.of_blocks
          ~env_keys:[ ("TOKEN", false) ]
          blocks));
  (match toks with
  | first :: _ ->
      check "first token is the fence lang"
        (first.kind = Httui_lang.Semantic_tokens.Fence_lang
        && String.sub doc first.t_start (first.t_stop - first.t_start) = "http"
        )
  | [] -> check "first token is the fence lang" false);
  check "fence info covers only the alias= prefix"
    (List.exists
       (fun (t : Httui_lang.Semantic_tokens.t) ->
         t.kind = Httui_lang.Semantic_tokens.Fence_info
         && String.sub doc t.t_start (t.t_stop - t.t_start) = "alias=")
       toks);
  check "req1 declaration keeps its alias token"
    (List.exists
       (fun (t : Httui_lang.Semantic_tokens.t) ->
         t.declaration
         && t.kind = Httui_lang.Semantic_tokens.Alias
         && String.sub doc t.t_start (t.t_stop - t.t_start) = "req1")
       toks);
  check "GET is a method token"
    (List.exists
       (fun (t : Httui_lang.Semantic_tokens.t) ->
         t.kind = Httui_lang.Semantic_tokens.Http_method
         && String.sub doc t.t_start (t.t_stop - t.t_start) = "GET")
       toks);
  check "ghost name token is unresolved"
    (List.exists
       (fun (t : Httui_lang.Semantic_tokens.t) ->
         t.unresolved
         && String.sub doc t.t_start (t.t_stop - t.t_start) = "ghost")
       toks);
  check "TOKEN is env var kind"
    (List.exists
       (fun (t : Httui_lang.Semantic_tokens.t) ->
         t.kind = Httui_lang.Semantic_tokens.Env_var
         && String.sub doc t.t_start (t.t_stop - t.t_start) = "TOKEN")
       toks);
  check "tokens sorted by position"
    (let rec sorted = function
       | (a : Httui_lang.Semantic_tokens.t) :: (b :: _ as rest) ->
           a.t_start <= b.t_start && sorted rest
       | _ -> true
     in
     sorted toks);

  (* refs inside header values: HTTP tokens are carved around the ref so
     LSP tokens never overlap *)
  let hdr_doc =
    "```http alias=a\nGET /x\nAuthorization: Bearer {{TOKEN}}\n```\n"
  in
  let hdr_toks =
    Httui_lang.Semantic_tokens.of_blocks (Httui_lang.Fence_scanner.scan hdr_doc)
  in
  check "header tokens never overlap ref tokens"
    (let rec disjoint = function
       | (a : Httui_lang.Semantic_tokens.t) :: (b :: _ as rest) ->
           a.t_stop <= b.t_start && disjoint rest
       | _ -> true
     in
     disjoint hdr_toks);
  check "header name and carved value are emitted"
    (List.exists
       (fun (t : Httui_lang.Semantic_tokens.t) ->
         t.kind = Httui_lang.Semantic_tokens.Http_header_name
         && String.sub hdr_doc t.t_start (t.t_stop - t.t_start)
            = "Authorization")
       hdr_toks
    && List.exists
         (fun (t : Httui_lang.Semantic_tokens.t) ->
           t.kind = Httui_lang.Semantic_tokens.Http_header_value)
         hdr_toks);

  (* db blocks only carry fence tokens, never http structure *)
  let db_doc = "```db-postgres alias=q1 limit=50\nSELECT 1\n```\n" in
  let db_toks =
    Httui_lang.Semantic_tokens.of_blocks (Httui_lang.Fence_scanner.scan db_doc)
  in
  check "db block emits fence tokens"
    (List.exists
       (fun (t : Httui_lang.Semantic_tokens.t) ->
         t.kind = Httui_lang.Semantic_tokens.Fence_lang)
       db_toks
    && List.exists
         (fun (t : Httui_lang.Semantic_tokens.t) ->
           t.kind = Httui_lang.Semantic_tokens.Fence_info
           && String.sub db_doc t.t_start (t.t_stop - t.t_start) = "limit=50")
         db_toks);
  check "db block emits no http tokens"
    (not
       (List.exists
          (fun (t : Httui_lang.Semantic_tokens.t) ->
            match t.kind with
            | Httui_lang.Semantic_tokens.Http_method
            | Httui_lang.Semantic_tokens.Http_header_name
            | Httui_lang.Semantic_tokens.Http_header_value ->
                true
            | _ -> false)
          db_toks));

  (* query continuation lines, [#] lines and JSON bodies *)
  let body_doc =
    "```http alias=a\n\
     POST /x\n\
     ?page=2&size={{N}}\n\
     # a comment\n\
     # ?off=1\n\
     Content-Type: application/json\n\n\
     {\"name\": \"ana\", \"n\": -3.5e2, \"ok\": true, \"x\": null, \"t\": \
     \"{{T}}\"}\n\
     ```\n"
  in
  let kinds_of doc =
    Httui_lang.Semantic_tokens.of_blocks (Httui_lang.Fence_scanner.scan doc)
    |> List.map (fun (t : Httui_lang.Semantic_tokens.t) ->
        (String.sub doc t.t_start (t.t_stop - t.t_start), t.kind))
  in
  let body_kinds = kinds_of body_doc in
  let module K = Httui_lang.Semantic_tokens in
  let has_tok text kind = List.mem (text, kind) body_kinds in
  check "a query line splits into keys, values and punctuation"
    (has_tok "?" K.Punctuation && has_tok "page" K.Query_key
   && has_tok "=" K.Punctuation && has_tok "2" K.Query_value
   && has_tok "&" K.Punctuation && has_tok "size" K.Query_key);
  check "a ref in a query value keeps its own tokens"
    (has_tok "N" K.Env_var
    && List.filter (fun (_, k) -> k = K.Query_value) body_kinds
       = [ ("2", K.Query_value) ]);
  check "comment and disabled lines are comments"
    (has_tok "# a comment" K.Comment && has_tok "# ?off=1" K.Comment);
  check "a JSON body has keys, strings, numbers, literals and punctuation"
    (has_tok "\"name\"" K.Json_key
    && has_tok "\"ana\"" K.Json_string
    && has_tok "-3.5e2" K.Json_number
    && has_tok "true" K.Json_literal
    && has_tok "null" K.Json_literal
    && has_tok "{" K.Punctuation && has_tok ":" K.Punctuation
    && has_tok "," K.Punctuation);
  check "a ref inside a JSON string is carved out of the string"
    (has_tok "T" K.Env_var && not (has_tok "\"{{T}}\"" K.Json_string));
  check "body tokens never overlap"
    (let rec disjoint = function
       | (a : K.t) :: (b :: _ as rest) -> a.t_stop <= b.t_start && disjoint rest
       | _ -> true
     in
     disjoint
       (Httui_lang.Semantic_tokens.of_blocks
          (Httui_lang.Fence_scanner.scan body_doc)));
  check "a non-JSON body gets no JSON tokens"
    (kinds_of "```http\nPOST /x\n\nname=ana&n=1\n```\n"
    |> List.for_all (fun (_, k) ->
        match k with
        | K.Json_key | K.Json_string | K.Json_number | K.Json_literal
        | K.Punctuation ->
            false
        | _ -> true));
  let shell_doc =
    "```shell alias=s\n\
     # setup {{X}} here\n\
    \  # indented\n\
     echo hi # trailing\n\
     ```\n"
  in
  let shell_kinds = kinds_of shell_doc in
  check "shell comment lines are comments, refs carved out"
    (List.mem ("# setup ", K.Comment) shell_kinds
    && List.mem (" here", K.Comment) shell_kinds
    && List.mem ("# indented", K.Comment) shell_kinds);
  check "a trailing shell comment is not a comment line"
    (not
       (List.exists
          (fun (t, k) -> k = K.Comment && has t "trailing")
          shell_kinds));

  (* a request line that does not parse yields no http tokens *)
  let broken = "```http alias=a\nget lowercase\n```\n" in
  check "broken request line yields no method token"
    (not
       (List.exists
          (fun (t : Httui_lang.Semantic_tokens.t) ->
            t.kind = Httui_lang.Semantic_tokens.Http_method)
          (Httui_lang.Semantic_tokens.of_blocks
             (Httui_lang.Fence_scanner.scan broken))));

  (* --- shapes: typed path resolution --- *)
  let module S = Httui_lang.Shape in
  let body =
    S.Object_
      [
        ("id", S.Scalar "number");
        ("name", S.Scalar "string");
        ("items", S.Array_ (Some (S.Object_ [ ("sku", S.Scalar "string") ])));
        ("empty", S.Array_ None);
      ]
  in
  let user_shape = S.Object_ [ ("body", body) ] in
  check "resolve scalar field"
    (S.resolve_ref ~response:user_shape ~db:false [ "response"; "body"; "id" ]
    = S.Found (S.Scalar "number"));
  check "envelope exposes status"
    (S.resolve_ref ~response:user_shape ~db:false [ "status" ]
    = S.Found (S.Scalar "string"));
  check "missing field reports level and candidates"
    (match
       S.resolve_ref ~response:user_shape ~db:false
         [ "response"; "body"; "nme" ]
     with
    | S.Missing { index = 2; segment = "nme"; available } ->
        List.mem "name" available
    | _ -> false);
  check "entering a scalar is not_object"
    (match
       S.resolve_ref ~response:user_shape ~db:false
         [ "response"; "body"; "id"; "x" ]
     with
    | S.Not_object { index = 3; parent = "number"; _ } -> true
    | _ -> false);
  check "arrays auto-descend into the sampled element"
    (S.resolve_ref ~response:user_shape ~db:false
       [ "response"; "body"; "items"; "sku" ]
    = S.Found (S.Scalar "string"));
  check "empty array sample is opaque"
    (S.resolve_ref ~response:user_shape ~db:false
       [ "response"; "body"; "empty"; "x" ]
    = S.Opaque);
  let db_shape =
    S.Object_
      [
        ( "results",
          S.Array_
            (Some
               (S.Object_
                  [
                    ( "rows",
                      S.Array_ (Some (S.Object_ [ ("id", S.Scalar "number") ]))
                    );
                  ])) );
      ]
  in
  check "db view accepts first-row column at response level"
    (S.resolve_ref ~response:db_shape ~db:true [ "response"; "id" ]
    = S.Found (S.Scalar "number"));
  check "without db view the column is missing"
    (match S.resolve_ref ~response:db_shape ~db:false [ "response"; "id" ] with
    | S.Missing _ -> true
    | _ -> false);
  check "fields at the ref root are the envelope"
    (S.level_at ~response:user_shape ~db:false []
    = Some
        (S.Fields [ ("response", user_shape); ("status", S.Scalar "string") ]));
  check "fields after a path are the object keys"
    (match S.level_at ~response:user_shape ~db:false [ "response"; "body" ] with
    | Some (S.Fields fields) ->
        List.map fst fields = [ "id"; "name"; "items"; "empty" ]
    | _ -> false);
  check "an array level offers its elements, not the element's fields"
    (S.level_at ~response:user_shape ~db:false [ "response"; "body"; "items" ]
    = Some (S.Elements (S.Object_ [ ("sku", S.Scalar "string") ])));
  check "an empty array sample offers nothing"
    (S.level_at ~response:user_shape ~db:false [ "response"; "body"; "empty" ]
    = None);
  check "type_name flattens arrays"
    (S.type_name (S.Array_ (Some (S.Scalar "string"))) = "array<string>");
  check "suggest tolerates one edit on short names"
    (S.suggest "nme" [ "name"; "items" ] = Some "name");
  check "suggest rejects distant candidates"
    (S.suggest "zz" [ "id"; "name" ] = None);

  (* --- analyze with shapes --- *)
  let typed_doc =
    String.concat "\n"
      [
        "```http alias=req1";
        "GET /u";
        "```";
        "";
        "```http alias=req2";
        "GET /x?a={{req1.response.body.id}}&b={{req1.response.body.nme}}";
        "```";
        "";
      ]
  in
  let typed_blocks = Httui_lang.Fence_scanner.scan typed_doc in
  let shapes = [ ("req1", user_shape) ] in
  let find_sub needle =
    let n = String.length needle in
    let rec go i =
      if i + n > String.length typed_doc then failwith ("not found: " ^ needle)
      else if String.sub typed_doc i n = needle then i
      else go (i + 1)
    in
    go 0
  in
  check "no shapes, no field diagnostics"
    (Httui_lang.Analyze.diagnostics typed_blocks = []);
  (match Httui_lang.Analyze.diagnostics ~shapes typed_blocks with
  | [ d ] ->
      check "typo squiggle targets the bad segment"
        (String.sub typed_doc d.start_ (d.stop_ - d.start_) = "nme"
        && d.severity = Httui_lang.Analyze.Warning);
      check "typo message suggests the close field"
        (let needle = "did you mean 'name'?" in
         let rec has i =
           i + String.length needle <= String.length d.message
           && (String.sub d.message i (String.length needle) = needle
              || has (i + 1))
         in
         has 0)
  | l ->
      check "typo squiggle targets the bad segment" false;
      check "typo message suggests the close field" (List.length l = -1));
  let hover_md off =
    match Httui_lang.Analyze.hover_at ~shapes typed_blocks ~offset:off with
    | Some h -> h.markdown
    | None -> ""
  in
  let has_sub hay needle =
    let n = String.length needle in
    let rec go i =
      i + n <= String.length hay && (String.sub hay i n = needle || go (i + 1))
    in
    go 0
  in
  check "hover on a leaf segment shows its type"
    (has_sub (hover_md (find_sub "id}}&b")) "`number`");
  check "hover on an object segment lists fields"
    (let md = hover_md (find_sub "body.id") in
     has_sub md "object" && has_sub md "`name`: string");
  check "hover on a typo says not found with hint"
    (let md = hover_md (find_sub "nme") in
     has_sub md "not found" && has_sub md "did you mean 'name'?");
  let compl_doc =
    "```http alias=req1\n\
     GET /u\n\
     ```\n\n\
     ```http alias=req2\n\
     GET /x?a={{req1.response.body.\n\
     ```\n"
  in
  let compl_blocks = Httui_lang.Fence_scanner.scan compl_doc in
  let dot =
    let rec go i =
      if String.sub compl_doc i 14 = "response.body." then i + 14 else go (i + 1)
    in
    go 0
  in
  check "path completion offers the shape's fields with types"
    (Httui_lang.Analyze.completion_at ~shapes compl_doc compl_blocks ~offset:dot
    |> List.map (fun (i : Httui_lang.Analyze.completion_item) ->
        (i.label, i.field_type))
    = [
        ("id", Some "number");
        ("name", Some "string");
        ("items", Some "array<object>");
        ("empty", Some "array");
      ]);
  check "path completion without a shape is empty"
    (Httui_lang.Analyze.completion_at compl_doc compl_blocks ~offset:dot = []);

  (* --- $prev and numeric segments --- *)
  check "numeric segment consumes one array level"
    (S.resolve_ref ~response:user_shape ~db:false
       [ "response"; "body"; "items"; "0"; "sku" ]
    = S.Found (S.Scalar "string"));
  check "numeric segment into a scalar is not_object"
    (match
       S.resolve_ref ~response:user_shape ~db:false
         [ "response"; "body"; "id"; "0" ]
     with
    | S.Not_object _ -> true
    | _ -> false);
  check "prev resolution roots at the response, no envelope"
    (S.resolve_prev ~response:user_shape ~db:false [ "body"; "id" ]
    = S.Found (S.Scalar "number"));
  check "prev resolution arms the db view at the root"
    (S.resolve_prev ~response:db_shape ~db:true [ "id" ]
    = S.Found (S.Scalar "number"));
  let prev_doc =
    String.concat "\n"
      [
        "```http alias=req1";
        "GET /u";
        "```";
        "";
        "```http alias=req2";
        "GET /x?a={{$prev.body.id}}&b={{$prev.body.nme}}";
        "```";
        "";
      ]
  in
  let prev_blocks = Httui_lang.Fence_scanner.scan prev_doc in
  let find_in haystack needle =
    let n = String.length needle in
    let rec go i =
      if i + n > String.length haystack then failwith ("not found: " ^ needle)
      else if String.sub haystack i n = needle then i
      else go (i + 1)
    in
    go 0
  in
  check "prev ref parses with its segments"
    (match Httui_lang.Refs.of_block (List.nth prev_blocks 1) with
    | [ a; b ] ->
        a.name = "$prev" && b.name = "$prev" && List.length a.path_segments = 2
    | _ -> false);
  (match Httui_lang.Analyze.diagnostics ~shapes prev_blocks with
  | [ d ] ->
      check "prev typo squiggle targets the bad segment"
        (String.sub prev_doc d.start_ (d.stop_ - d.start_) = "nme"
        && d.severity = Httui_lang.Analyze.Warning)
  | l -> check "prev typo squiggle targets the bad segment" (List.length l = -1));
  check "prev without a block above is an error"
    (match
       Httui_lang.Analyze.diagnostics
         (Httui_lang.Fence_scanner.scan
            "```http alias=a\nGET /{{$prev.body}}\n```\n")
     with
    | [ d ] -> d.severity = Httui_lang.Analyze.Error
    | _ -> false);
  check "prev hover on a leaf segment shows its type"
    (match
       Httui_lang.Analyze.hover_at ~shapes prev_blocks
         ~offset:(find_in prev_doc "id}}&b")
     with
    | Some h -> has_sub h.markdown "`number`"
    | None -> false);
  check "prev hover on the name shows the previous block"
    (match
       Httui_lang.Analyze.hover_at ~shapes prev_blocks
         ~offset:(find_in prev_doc "$prev.body.id" + 1)
     with
    | Some h -> has_sub h.markdown "previous block" && has_sub h.markdown "req1"
    | None -> false);
  let prev_compl_doc =
    "```http alias=req1\n\
     GET /u\n\
     ```\n\n\
     ```http alias=req2\n\
     GET /x?a={{$prev.body.\n\
     ```\n"
  in
  let prev_compl_blocks = Httui_lang.Fence_scanner.scan prev_compl_doc in
  let prev_dot = find_in prev_compl_doc "$prev.body." + 11 in
  check "prev path completion offers the response fields"
    (Httui_lang.Analyze.completion_at ~shapes prev_compl_doc prev_compl_blocks
       ~offset:prev_dot
    |> List.map (fun (it : Httui_lang.Analyze.completion_item) -> it.label)
    = [ "id"; "name"; "items"; "empty" ]);
  check "prev is not offered in the alias list"
    (Httui_lang.Analyze.completion_at ~shapes prev_compl_doc prev_compl_blocks
       ~offset:(find_in prev_compl_doc "{{$prev" + 2)
    |> List.for_all (fun (it : Httui_lang.Analyze.completion_item) ->
        it.label <> "$prev"));
  check "prev name paints as an alias token"
    (List.exists
       (fun (t : Httui_lang.Semantic_tokens.t) ->
         t.kind = Httui_lang.Semantic_tokens.Alias
         && String.sub prev_doc t.t_start (t.t_stop - t.t_start) = "$prev")
       (Httui_lang.Semantic_tokens.of_blocks prev_blocks));

  (* --- value previews --- *)
  let module V = Httui_lang.Json_value in
  let resp_v =
    V.Object_
      [
        ( "body",
          V.Object_
            [
              ("id", V.Number "7");
              ("tags", V.Array_ [ V.String "a"; V.String "b" ]);
            ] );
      ]
  in
  check "value at a path"
    (V.resolve_ref ~response:resp_v ~status:"success" ~db:false
       [ "response"; "body"; "id" ]
    = Some (V.Number "7"));
  check "value of status"
    (V.resolve_ref ~response:resp_v ~status:"success" ~db:false [ "status" ]
    = Some (V.String "success"));
  check "value numeric segment indexes the real array"
    (V.resolve_ref ~response:resp_v ~status:"s" ~db:false
       [ "response"; "body"; "tags"; "1" ]
    = Some (V.String "b"));
  check "value navigation is strict"
    (V.resolve_ref ~response:resp_v ~status:"s" ~db:false
       [ "response"; "body"; "tags"; "x" ]
    = None);
  check "preview truncates long values"
    ( V.preview ~max_len:10 (V.String "0123456789012345xyz") |> fun s ->
      String.length s <= 16 && has_sub s "\xe2\x80\xa6" );
  check "preview keeps UTF-8 text as is"
    (V.preview (V.String "Jos\xc3\xa9") = "\"Jos\xc3\xa9\"");
  check "preview escapes only quotes, backslashes and control characters"
    (V.preview (V.String "a\"b\\c\nd") = "\"a\\\"b\\\\c\\nd\"");
  check "preview truncation never splits a UTF-8 sequence"
    (V.preview ~max_len:4 (V.String "\xc3\xa9\xc3\xa9\xc3\xa9")
    = "\"\xc3\xa9\xe2\x80\xa6");
  check "db view value reads the first-row column"
    (V.resolve_prev
       ~response:
         (V.Object_
            [
              ( "results",
                V.Array_
                  [
                    V.Object_
                      [
                        ("rows", V.Array_ [ V.Object_ [ ("id", V.Number "1") ] ]);
                      ];
                  ] );
            ])
       ~db:true [ "id" ]
    = Some (V.Number "1"));
  check "db view shape accepts the numeric results shortcut"
    (S.resolve_ref ~response:db_shape ~db:true
       [ "response"; "0"; "rows"; "0"; "id" ]
    = S.Found (S.Scalar "number"));
  let vals = [ ("req1", (resp_v, "success")) ] in
  check "hover appends the last value"
    (match
       Httui_lang.Analyze.hover_at ~shapes ~values:vals typed_blocks
         ~offset:(find_sub "id}}&b")
     with
    | Some h -> has_sub h.markdown "last value: `7`"
    | None -> false);
  check "hover on the alias name shows the full-path value"
    (match
       Httui_lang.Analyze.hover_at ~shapes ~values:vals typed_blocks
         ~offset:(find_sub "req1.response.body.id")
     with
    | Some h -> has_sub h.markdown "last value: `7`"
    | None -> false);

  (* a result stored without a shape (older runs, failed shell runs) types
     its refs through a skeleton inferred from the value *)
  check "a value's skeleton matches the executor's shape"
    (S.of_value resp_v
    = S.Object_
        [
          ( "body",
            S.Object_
              [
                ("id", S.Scalar "number");
                ("tags", S.Array_ (Some (S.Scalar "string")));
              ] );
        ]);
  check "an empty array value has no sampled element"
    (S.of_value (V.Array_ []) = S.Array_ None);
  check "hover types a ref from the value when no shape was stored"
    (match
       Httui_lang.Analyze.hover_at ~values:vals typed_blocks
         ~offset:(find_sub "id}}&b")
     with
    | Some h -> has_sub h.markdown "`number`" && has_sub h.markdown "`7`"
    | None -> false);
  check "diagnostics fall back to the value's skeleton"
    (match Httui_lang.Analyze.diagnostics ~values:vals typed_blocks with
    | [ d ] -> String.sub typed_doc d.start_ (d.stop_ - d.start_) = "nme"
    | _ -> false);
  check "completion falls back to the value's skeleton"
    (Httui_lang.Analyze.completion_at ~values:vals compl_doc compl_blocks
       ~offset:dot
    |> List.map (fun (i : Httui_lang.Analyze.completion_item) -> i.label)
    = [ "id"; "tags" ]);
  check "a stored shape wins over the value's skeleton"
    (Httui_lang.Analyze.completion_at ~shapes ~values:vals compl_doc
       compl_blocks ~offset:dot
    |> List.map (fun (i : Httui_lang.Analyze.completion_item) -> i.label)
    = [ "id"; "name"; "items"; "empty" ]);

  (* --- arrays in ref paths: completion offers indices, a numeric
     segment steps into the element --- *)
  let arr_doc =
    "```http alias=req1\n\
     GET /u\n\
     ```\n\n\
     ```http alias=req2\n\
     GET /a?a={{req1.response.body.items.\n\
     GET /b?b={{req1.response.body.items.0.\n\
     GET /c?c={{req1.response.body.items[0].\n\
     ```\n"
  in
  let arr_blocks = Httui_lang.Fence_scanner.scan arr_doc in
  let after needle = find_in arr_doc needle + String.length needle in
  let arr_items ?(values = []) needle =
    Httui_lang.Analyze.completion_at ~shapes ~values arr_doc arr_blocks
      ~offset:(after needle)
  in
  check "an array level completes its first index, typed by the element"
    (arr_items "a={{req1.response.body.items."
    |> List.map (fun (i : Httui_lang.Analyze.completion_item) ->
        (i.label, i.field_type))
    = [ ("0", Some "object") ]);
  let item_v sku = V.Object_ [ ("sku", V.String sku) ] in
  let many n =
    [
      ( "req1",
        ( V.Object_
            [
              ( "body",
                V.Object_
                  [
                    ( "items",
                      V.Array_ (List.init n (fun j -> item_v (string_of_int j)))
                    );
                  ] );
            ],
          "success" ) );
    ]
  in
  check "an array level completes the stored array's real indices"
    (arr_items ~values:(many 3) "a={{req1.response.body.items."
    |> List.map (fun (i : Httui_lang.Analyze.completion_item) -> i.label)
    = [ "0"; "1"; "2" ]);
  check "index items sort numerically"
    ( arr_items ~values:(many 12) "a={{req1.response.body.items."
    |> List.map (fun (i : Httui_lang.Analyze.completion_item) -> i.sort_text)
    |> fun l -> List.sort compare l = l && List.nth l 10 = Some "000010" );
  check "index items are capped"
    (List.length (arr_items ~values:(many 80) "a={{req1.response.body.items.")
    = Httui_lang.Analyze.max_index_items);
  check "a numeric segment completes the element's fields"
    (arr_items "b={{req1.response.body.items.0."
    |> List.map (fun (i : Httui_lang.Analyze.completion_item) -> i.label)
    = [ "sku" ]);
  check "a bracket index completes the element's fields"
    (arr_items "c={{req1.response.body.items[0]."
    |> List.map (fun (i : Httui_lang.Analyze.completion_item) -> i.label)
    = [ "sku" ]);
  (* closed refs only: unclosed ones above would swallow the line *)
  let idx_doc =
    "```http alias=req1\n\
     GET /u\n\
     ```\n\n\
     ```http alias=req2\n\
     GET /d?d={{req1.response.body.items.1.sku}}\n\
     ```\n"
  in
  let idx_blocks = Httui_lang.Fence_scanner.scan idx_doc in
  check "a numeric segment raises no diagnostic"
    (Httui_lang.Analyze.diagnostics ~shapes idx_blocks = []);
  check "hover on a numeric segment shows the element"
    (match
       Httui_lang.Analyze.hover_at ~shapes ~values:(many 3) idx_blocks
         ~offset:(find_in idx_doc "1.sku")
     with
    | Some h ->
        has_sub h.markdown "items.1** — object" && has_sub h.markdown "`sku`"
    | None -> false);
  check "hover past a numeric segment shows that element's value"
    (match
       Httui_lang.Analyze.hover_at ~shapes ~values:(many 3) idx_blocks
         ~offset:(find_in idx_doc "sku}}")
     with
    | Some h -> has_sub h.markdown "last value: `\"1\"`"
    | None -> false);

  (* --- completion details: value hints and result state --- *)
  check "value hints render scalars as themselves"
    (List.map V.hint [ V.Null; V.Bool true; V.Number "42"; V.String "select" ]
    = [ "null"; "true"; "42"; "\"select\"" ]);
  check "value hints render containers by size"
    (List.map V.hint
       [
         V.Array_ [ V.Null; V.Null ];
         V.Object_ [ ("a", V.Null) ];
         V.Object_ [ ("a", V.Null); ("b", V.Null) ];
       ]
    = [ "Array(2)"; "{1 key}"; "{2 keys}" ]);
  check "value hints cut long strings on a character boundary"
    (V.hint ~max_chars:3 (V.String "\xc3\xa9\xc3\xa9\xc3\xa9\xc3\xa9")
     = "\"\xc3\xa9\xc3\xa9\xe2\x80\xa6\""
    && V.hint ~max_chars:3 (V.String "abc") = "\"abc\"");
  let hinted =
    Httui_lang.Analyze.completion_at ~shapes ~values:vals compl_doc compl_blocks
      ~offset:dot
    |> List.map (fun (i : Httui_lang.Analyze.completion_item) ->
        (i.label, i.value_hint))
  in
  check "field items carry their last value's hint"
    (List.assoc_opt "id" hinted = Some (Some "7")
    && List.assoc_opt "name" hinted = Some None);
  check "index items carry each element's hint"
    (arr_items ~values:(many 2) "a={{req1.response.body.items."
    |> List.map (fun (i : Httui_lang.Analyze.completion_item) -> i.value_hint)
    = [ Some "{1 key}"; Some "{1 key}" ]);
  let alias_items ?(values = []) ?(shapes = []) () =
    Httui_lang.Analyze.completion_at ~shapes ~values doc blocks
      ~offset:after_open
    |> List.map (fun (i : Httui_lang.Analyze.completion_item) ->
        (i.label, i.has_result))
  in
  check "alias items know whether a result is stored"
    (alias_items () = [ ("req1", false) ]
    && alias_items ~values:vals () = [ ("req1", true) ]
    && alias_items ~shapes () = [ ("req1", true) ]);

  (* --- hover on refs in prose, resolved against the blocks above --- *)
  let prose_doc =
    "Intro {{BASE_URL}}\n\n\
     ```http alias=req1\n\
     GET /u\n\
     ```\n\n\
     See {{req1.response.body.id}} and {{later.x}}\n\n\
     ```json\n\
     {{req1.response.body.id}}\n\
     ```\n\n\
     ```http alias=later\n\
     GET /v\n\
     ```\n"
  in
  let prose_blocks = Httui_lang.Fence_scanner.scan prose_doc in
  let prose_hover ?(with_doc = true) needle =
    let offset = find_in prose_doc needle in
    match
      if with_doc then
        Httui_lang.Analyze.hover_at ~doc:prose_doc
          ~env_keys:[ ("BASE_URL", false) ]
          ~env_name:"dev"
          ~env_values:[ ("BASE_URL", "https://x.dev") ]
          ~shapes ~values:vals prose_blocks ~offset
      else Httui_lang.Analyze.hover_at ~shapes ~values:vals prose_blocks ~offset
    with
    | Some h -> h.markdown
    | None -> ""
  in
  check "hover on an env var in prose shows its value"
    (has_sub (prose_hover "BASE_URL") "`https://x.dev`");
  check "hover on a block ref in prose is typed by the block above"
    (let md = prose_hover "id}} and" in
     has_sub md "`number`" && has_sub md "last value: `7`");
  check "a prose ref only sees the blocks above it"
    (has_sub (prose_hover "later.x") "unknown block alias");
  check "no prose hover inside a non-executable fence"
    (prose_hover "id}}\n```" = "");
  check "prose hover needs the document text"
    (prose_hover ~with_doc:false "BASE_URL" = "");

  (* --- the canonical form is {{alias.response.<path>}}: a path that skips
     [response] gets a fix, not a field-not-found nor an envelope value --- *)
  let resp_doc =
    "```http alias=req\n\
     GET /u\n\
     ```\n\n\
     ```db-postgres alias=q\n\
     SELECT 1\n\
     ```\n\n\
     ```shell alias=sh\n\
     echo\n\
     ```\n\n\
     ```http alias=use\n\
     GET /{{req.body.items[0].sku}}/{{req.status}}/{{req.nope}}\n\
     X-A: {{q.results}} {{q.status}} {{sh.stdout}} {{$prev.exit_code}}\n\
     ```\n"
  in
  let resp_blocks = Httui_lang.Fence_scanner.scan resp_doc in
  let tui_http =
    S.Object_
      [
        ("status", S.Scalar "number");
        ( "body",
          S.Object_
            [
              ( "items",
                S.Array_ (Some (S.Object_ [ ("sku", S.Scalar "string") ])) );
            ] );
      ]
  in
  let resp_diags ?(shapes = []) () =
    Httui_lang.Analyze.diagnostics ~shapes resp_blocks
    |> List.map (fun (d : Httui_lang.Analyze.diagnostic) ->
        (String.sub resp_doc d.start_ (d.stop_ - d.start_), d.message))
  in
  check "without a shape, response fields used without response are flagged"
    (resp_diags ()
    = [
        ("body", "Missing `response`: use {{req.response.body.items[0].sku}}");
        ("status", "Missing `response`: use {{req.response.status}}");
        ("results", "Missing `response`: use {{q.response.results}}");
      ]);
  check "with a shape, a path that resolves under response is flagged"
    (resp_diags ~shapes:[ ("req", tui_http) ] ()
    |> List.filter (fun (_, m) -> has_sub m "Missing `response`")
    |> List.map fst
    = [ "body"; "status"; "results" ]);
  check "with a shape, a path that resolves nowhere stays field-not-found"
    (List.exists
       (fun (t, m) -> t = "nope" && has_sub m "not found")
       (resp_diags ~shapes:[ ("req", tui_http) ] ()));
  let desktop_http = S.Object_ [ ("status_code", S.Scalar "number") ] in
  check "the envelope status stays valid when the response has none"
    (not
       (List.exists
          (fun (t, _) -> t = "status")
          (resp_diags ~shapes:[ ("req", desktop_http) ] ())));
  let resp_hover ?(shapes = []) ?(values = []) needle =
    match
      Httui_lang.Analyze.hover_at ~shapes ~values resp_blocks
        ~offset:(find_in resp_doc needle)
    with
    | Some h -> h.markdown
    | None -> ""
  in
  let req_vals =
    [ ("req", (V.Object_ [ ("status", V.Number "200") ], "success")) ]
  in
  check "hover on a ref without response shows the fix, not the envelope value"
    (let md =
       resp_hover ~shapes:[ ("req", tui_http) ] ~values:req_vals "status}}"
     in
     has_sub md "missing `response`: use `{{req.response.status}}`"
     && not (has_sub md "success"));
  check "hover without a shape shows the fix too"
    (has_sub (resp_hover "body.items")
       "use `{{req.response.body.items[0].sku}}`");
  check "shell refs and $prev never need response"
    (not
       (List.exists
          (fun (t, _) -> t = "stdout" || t = "exit_code")
          (resp_diags ~shapes:[ ("req", tui_http) ] ())));

  (* --- storage rows match documents across path spellings: separators,
     a URI's "/C:/" leftover, drive-letter case (file URIs lower-case it),
     trailing slashes --- *)
  let module P = Httui_lang.Vault_path in
  check "canonical paths agree across Windows spellings"
    (List.map P.canonical
       [
         "C:\\Users\\x\\vault\\api.md";
         "/C:/Users/x/vault/api.md";
         "c:/Users/x/vault/api.md";
       ]
    = [
        "c:/Users/x/vault/api.md";
        "c:/Users/x/vault/api.md";
        "c:/Users/x/vault/api.md";
      ]);
  check "canonical paths keep POSIX paths and drop a trailing slash"
    (P.canonical "/home/x/vault/" = "/home/x/vault"
    && P.canonical "/" = "/"
    && P.canonical "C:\\" = "c:");
  let no_dirs _ = false in
  check "the client's root gives the relative path, whatever its spelling"
    (P.relative ~client_root:(Some "C:\\Users\\x\\vault") ~is_dir:no_dirs
       "/c:/Users/x/vault/team/api.md"
     = Some "team/api.md"
    && P.relative ~client_root:(Some "/home/x/vault/") ~is_dir:no_dirs
         "/home/x/vault/team/api.md"
       = Some "team/api.md");
  let win_marker d = d = "c:/Users/x/vault/envs" in
  check "a vault marker gives the relative path on a Windows path"
    (P.relative ~client_root:None ~is_dir:win_marker
       "C:\\Users\\x\\vault\\team\\api.md"
    = Some "team/api.md");
  check "a client root the document is not under falls back to the marker"
    (P.relative ~client_root:(Some "d:/other") ~is_dir:win_marker
       "c:/Users/x/vault/team/api.md"
    = Some "team/api.md");
  check "no root, no relative path"
    (P.relative ~client_root:None ~is_dir:no_dirs "c:/Users/x/vault/api.md"
    = None);
  let doc_path = "c:\\Users\\x\\vault\\team\\api.md" in
  let rel = Some "team/api.md" in
  check "an absolute row matches across separators and drive case"
    (P.row_matches ~file_path:doc_path ~relative:rel
       "C:/Users/x/vault/team/api.md"
    && P.row_matches ~file_path:"/C:/Users/x/vault/team/api.md" ~relative:rel
         "C:\\Users\\x\\vault\\team\\api.md");
  check "a relative row matches its own path, written with backslashes too"
    (P.row_matches ~file_path:doc_path ~relative:rel "team\\api.md"
    && P.row_matches ~file_path:doc_path ~relative:rel "team/api.md");
  check "a same-named row of another file does not match"
    ((not (P.row_matches ~file_path:doc_path ~relative:rel "api.md"))
    && not
         (P.row_matches ~file_path:"/home/x/vault/team/api.md"
            ~relative:(Some "team/api.md") "api.md"));
  check "without a root, a relative row matches by suffix"
    (P.row_matches ~file_path:doc_path ~relative:None "api.md");

  (* --- positions (UTF-16 with multibyte) --- *)
  let mdoc = "caf\xc3\xa9 {{x}}\n" in
  let p = Httui_lang.Doc_position.of_offset mdoc 5 in
  check "utf16 column after multibyte" (p.line = 0 && p.character = 4);
  check "offset/position roundtrip"
    (Httui_lang.Doc_position.to_offset mdoc p = 5);

  (* --- crash log --- *)
  let crash_dir =
    Filename.concat (Filename.get_temp_dir_name ()) "httui_crash_test"
  in
  (try Sys.rmdir crash_dir with _ -> ());
  let name =
    Httui_lang.Crash_log.write_to ~dir:crash_dir ~source:"lsp" ~body:"boom\nbt"
  in
  check "crash write returns a name"
    (match name with
    | Some n -> Filename.check_suffix n "-lsp.log"
    | None -> false);
  check "crash file holds the body"
    (match name with
    | Some n ->
        let ic = open_in_bin (Filename.concat crash_dir n) in
        let len = in_channel_length ic in
        let s = really_input_string ic len in
        close_in ic;
        s = "boom\nbt"
    | None -> false);
  check "crash source is sanitized of separators"
    (match
       Httui_lang.Crash_log.write_to ~dir:crash_dir ~source:"a/b" ~body:"x"
     with
    | Some n -> Filename.check_suffix n "-a_b.log"
    | None -> false);

  (* --- SQL grammar (tree-sitter-sql embed) --- *)
  let sql_kinds q = Httui_lang.Sql.kinds q in
  let has_kind q k = List.mem k (sql_kinds q) in
  let select = "SELECT id, name FROM users WHERE id = 5" in
  check "sql parses a SELECT into structured nodes"
    (has_kind select "select" && has_kind select "from"
   && has_kind select "where");
  check "sql exposes table refs as object_reference"
    (has_kind select "object_reference");
  check "sql exposes column refs as field" (List.mem "field" (sql_kinds select));
  check "sql exposes comparisons as binary_expression (type-check anchor)"
    (has_kind select "binary_expression");
  check "sql keeps keyword nodes for highlight"
    (has_kind select "keyword_select" && has_kind select "keyword_from");
  check "sql parses an INSERT with a values list"
    (let q = "INSERT INTO users (id, email) VALUES (1, 'a@b.c')" in
     has_kind q "insert" && has_kind q "object_reference");
  check "sql parses a multi-dialect quoted identifier (mysql backtick)"
    (has_kind "SELECT `id` FROM `t`" "object_reference");
  check "sql still yields nodes for a half-typed query (error recovery)"
    (let nodes = Httui_lang.Sql.walk "SELECT id FROM" in
     List.exists
       (fun (n : Httui_lang.Sql.node) -> n.kind = "keyword_select")
       nodes);
  check "sql walk offsets are shiftable by base"
    (match Httui_lang.Sql.walk ~base:100 "SELECT 1" with
    | n :: _ -> n.start_ >= 100
    | [] -> false);

  (* --- SQL semantic tokens (db-* blocks) --- *)
  let db_doc = "```db-postgres\nSELECT id FROM users WHERE id = 5\n```\n" in
  let db_toks =
    Httui_lang.Semantic_tokens.of_blocks (Httui_lang.Fence_scanner.scan db_doc)
  in
  let has_sql_kind toks k =
    List.exists (fun (t : Httui_lang.Semantic_tokens.t) -> t.kind = k) toks
  in
  check "db block emits sql keyword tokens"
    (has_sql_kind db_toks Httui_lang.Semantic_tokens.Sql_keyword);
  check "db block emits sql identifier tokens"
    (has_sql_kind db_toks Httui_lang.Semantic_tokens.Sql_identifier);
  check "db block emits sql number literal token"
    (has_sql_kind db_toks Httui_lang.Semantic_tokens.Sql_number);
  check "sql keyword token lands on SELECT (doc-absolute offset)"
    (List.exists
       (fun (t : Httui_lang.Semantic_tokens.t) ->
         t.kind = Httui_lang.Semantic_tokens.Sql_keyword
         && String.sub db_doc t.t_start (t.t_stop - t.t_start) = "SELECT")
       db_toks);
  check "db block emits sql string literal token"
    (has_sql_kind
       (Httui_lang.Semantic_tokens.of_blocks
          (Httui_lang.Fence_scanner.scan
             "```db-postgres\nSELECT * FROM t WHERE s = 'x'\n```\n"))
       Httui_lang.Semantic_tokens.Sql_string);
  check "db block emits sql comment token"
    (has_sql_kind
       (Httui_lang.Semantic_tokens.of_blocks
          (Httui_lang.Fence_scanner.scan
             "```db-postgres\n-- note\nSELECT 1\n```\n"))
       Httui_lang.Semantic_tokens.Sql_comment);
  check "http block emits no sql tokens"
    (not (has_sql_kind toks Httui_lang.Semantic_tokens.Sql_keyword));

  (* --- refs embedded inside SQL (db-* blocks) --- *)
  let sql_ref_doc =
    "```http alias=req1\n\
     GET /u\n\
     ```\n\n\
     ```db-postgres\n\
     SELECT * FROM t WHERE id = {{req1.response.body.id}}\n\
     ```\n"
  in
  let sql_ref_blocks = Httui_lang.Fence_scanner.scan sql_ref_doc in
  let sql_ref_toks = Httui_lang.Semantic_tokens.of_blocks sql_ref_blocks in
  let ref_name_start =
    let i = ref 0 and needle = "{{req1" in
    let rec find j =
      if j + String.length needle > String.length sql_ref_doc then -1
      else if String.sub sql_ref_doc j (String.length needle) = needle then
        j + 2
      else find (j + 1)
    in
    i := find 0;
    !i
  in
  check "ref name inside SQL is an alias token, not a SQL identifier"
    (List.exists
       (fun (t : Httui_lang.Semantic_tokens.t) ->
         t.kind = Httui_lang.Semantic_tokens.Alias
         && (not t.declaration)
         && String.sub sql_ref_doc t.t_start (t.t_stop - t.t_start) = "req1")
       sql_ref_toks);
  check "ref path segment inside SQL carries a ref_path token"
    (List.exists
       (fun (t : Httui_lang.Semantic_tokens.t) ->
         t.kind = Httui_lang.Semantic_tokens.Ref_path
         && String.sub sql_ref_doc t.t_start (t.t_stop - t.t_start) = "body")
       sql_ref_toks);
  check "SQL highlight does not paint over the embedded ref (holes carved out)"
    (List.for_all
       (fun (t : Httui_lang.Semantic_tokens.t) ->
         match t.kind with
         | Httui_lang.Semantic_tokens.Sql_keyword | Sql_identifier | Sql_string
         | Sql_number | Sql_comment ->
             (* no SQL token may start at or after the ref name start *)
             t.t_start < ref_name_start
         | _ -> true)
       sql_ref_toks);

  (* --- schema-aware SQL completion --- *)
  let module C = Httui_lang.Sql_completion in
  let col name ty = Httui_lang.Sql.{ name; data_type = Some ty } in
  let sql_tables =
    Httui_lang.Sql.
      [
        {
          schema = Some "public";
          name = "users";
          columns = [ col "id" "integer"; col "email" "text" ];
        };
        {
          schema = Some "public";
          name = "orders";
          columns = [ col "total" "numeric"; col "user_id" "integer" ];
        };
        {
          schema = Some "audit";
          name = "events";
          columns = [ col "kind" "text" ];
        };
      ]
  in
  let complete ?(dialect = Httui_lang.Sql.Generic) text =
    C.complete ~dialect ~tables:sql_tables ~text ~offset:(String.length text) ()
  in
  (* [|] marks the cursor *)
  let complete_at ?(dialect = Httui_lang.Sql.Generic) marked =
    let i = String.index marked '|' in
    let text =
      String.sub marked 0 i
      ^ String.sub marked (i + 1) (String.length marked - i - 1)
    in
    C.complete ~dialect ~tables:sql_tables ~text ~offset:i ()
  in
  let labels_of kind items =
    List.filter_map
      (fun (c : C.item) -> if c.kind = kind then Some c.label else None)
      items
    |> List.sort compare
  in
  let tables_of = labels_of C.Table and columns_of = labels_of C.Column in
  let has_label l items = List.exists (fun (c : C.item) -> c.label = l) items in
  check "dialect from fence lang"
    (Httui_lang.Sql.dialect_of_lang "db" = Httui_lang.Sql.Generic
    && Httui_lang.Sql.dialect_of_lang "db-postgres" = Httui_lang.Sql.Postgres
    && Httui_lang.Sql.dialect_of_lang "db-mysql" = Httui_lang.Sql.Mysql
    && Httui_lang.Sql.dialect_of_lang "db-sqlite" = Httui_lang.Sql.Sqlite);
  check "completion after FROM offers every table"
    (tables_of (complete "SELECT * FROM ") = [ "events"; "orders"; "users" ]);
  check "the partial word is left for the client to filter"
    (tables_of (complete "SELECT * FROM us") = [ "events"; "orders"; "users" ]);
  check "a table slot also offers keywords and the schemas"
    (let cs = complete "SELECT * FROM " in
     has_label "SELECT" cs && labels_of C.Schema cs = [ "audit"; "public" ]);
  check "a single schema is not offered as a qualifier"
    (labels_of C.Schema
       (C.complete
          ~tables:[ List.hd sql_tables ]
          ~text:"SELECT * FROM " ~offset:14 ())
    = []);
  check "after WHERE only the columns of tables in scope are offered"
    (columns_of (complete "SELECT * FROM users WHERE ") = [ "email"; "id" ]);
  check "with no table in scope every column is offered"
    (let cs = columns_of (complete "SELECT ") in
     List.mem "total" cs && List.mem "kind" cs && List.mem "email" cs);
  check "table-dot offers that table's columns and no keywords"
    (let cs = complete "SELECT users." in
     columns_of cs = [ "email"; "id" ] && labels_of C.Keyword cs = []);
  check "alias-dot resolves FROM users u"
    (columns_of (complete "SELECT * FROM users u WHERE u.") = [ "email"; "id" ]);
  check "AS and JOIN aliases resolve, even when declared after the cursor"
    (columns_of
       (complete_at
          "SELECT o.| FROM users AS u JOIN orders o ON o.user_id = u.id")
    = [ "total"; "user_id" ]);
  check "an unknown qualifier offers nothing"
    (complete "SELECT * FROM users WHERE x." = []);
  check "a schema qualifier lists that schema's tables"
    (tables_of (complete "SELECT * FROM audit.") = [ "events" ]);
  check "a schema.table qualifier lists its columns"
    (columns_of (complete "SELECT audit.events.") = [ "kind" ]);
  check "a comma in a FROM list is a table slot"
    (tables_of (complete "SELECT * FROM users, ")
    = [ "events"; "orders"; "users" ]);
  check "a comma in a select list is a column slot"
    (let cs = complete_at "SELECT id, | FROM users" in
     columns_of cs = [ "email"; "id" ] && tables_of cs = []);
  check "INSERT INTO t ( offers t's columns"
    (columns_of (complete "INSERT INTO orders (") = [ "total"; "user_id" ]);
  check "UPDATE t SET offers t's columns"
    (columns_of (complete "UPDATE users SET ") = [ "email"; "id" ]);
  check "scope is per statement"
    (columns_of (complete "SELECT * FROM orders;\nSELECT * FROM users WHERE ")
    = [ "email"; "id" ]);
  check "table names match case-insensitively"
    (columns_of (complete "SELECT * FROM USERS WHERE ") = [ "email"; "id" ]);
  check "a quoted table name and its alias resolve"
    (columns_of (complete "SELECT * FROM \"users\" u WHERE u.")
    = [ "email"; "id" ]);
  check "nothing inside a string literal"
    (complete "SELECT * FROM users WHERE email = 'ab" = []);
  check "nothing inside a line comment" (complete "-- pick from us" = []);
  check "nothing inside a block comment" (complete "SELECT /* from " = []);
  check "nothing inside an open ref"
    (complete "SELECT * FROM users WHERE id = {{req1." = []);
  check "completion resumes after a closed ref"
    (columns_of (complete "SELECT * FROM users WHERE id = {{req1.id}} AND ")
    = [ "email"; "id" ]);
  check "a doubled quote does not end the literal"
    (columns_of (complete "SELECT * FROM users WHERE email = 'it''s' AND ")
    = [ "email"; "id" ]);
  check "MySQL backslash escapes inside literals"
    (columns_of
       (complete ~dialect:Httui_lang.Sql.Mysql
          "SELECT * FROM users WHERE email = 'it\\'s' AND ")
    = [ "email"; "id" ]);
  check "dialect keywords: RETURNING on Postgres only"
    (has_label "RETURNING" (complete ~dialect:Httui_lang.Sql.Postgres "SELECT ")
    && not (has_label "RETURNING" (complete "SELECT ")));
  check "dialect keywords: MySQL and SQLite extras"
    (has_label "STRAIGHT_JOIN"
       (complete ~dialect:Httui_lang.Sql.Mysql "SELECT ")
    && has_label "PRAGMA" (complete ~dialect:Httui_lang.Sql.Sqlite "SELECT "));
  check "dialect functions: DATE_TRUNC on Postgres, not on SQLite"
    (has_label "DATE_TRUNC"
       (complete ~dialect:Httui_lang.Sql.Postgres "SELECT ")
    && not
         (has_label "DATE_TRUNC"
            (complete ~dialect:Httui_lang.Sql.Sqlite "SELECT ")));
  check "generic SQL still offers the common aggregates"
    (labels_of C.Function (complete "SELECT ") |> List.mem "COUNT");
  check "a word that is both keyword and function is listed once"
    (List.length
       (List.filter
          (fun (c : C.item) -> c.label = "CASE")
          (complete ~dialect:Httui_lang.Sql.Postgres "SELECT "))
    = 1);
  check "column detail carries the type"
    (List.exists
       (fun (c : C.item) ->
         c.label = "email"
         && match c.detail with Some d -> has_sub d "text" | None -> false)
       (complete "SELECT * FROM users WHERE "));
  check "table detail names its schema"
    (List.exists
       (fun (c : C.item) ->
         c.label = "users" && c.detail = Some "public schema")
       (complete "SELECT * FROM "));

  (* --- cross-language ref-vs-column type check --- *)
  let tc_shape =
    Httui_lang.Shape.(Object_ [ ("body", Object_ [ ("id", Scalar "number") ]) ])
  in
  let tc_tables col_type =
    [
      Httui_lang.Sql.
        {
          schema = None;
          name = "t";
          columns = [ { name = "email"; data_type = Some col_type } ];
        };
    ]
  in
  let tc_diags col_type =
    let doc =
      "```http alias=req1\n\
       GET /u\n\
       ```\n\n\
       ```db-pg\n\
       SELECT * FROM t WHERE email = {{req1.response.body.id}}\n\
       ```\n"
    in
    Httui_lang.Analyze.diagnostics
      ~shapes:[ ("req1", tc_shape) ]
      ~sql_tables_for:(fun _ -> tc_tables col_type)
      (Httui_lang.Fence_scanner.scan doc)
  in
  check "type mismatch (text column vs number ref) is flagged"
    (List.exists
       (fun (d : Httui_lang.Analyze.diagnostic) ->
         has_sub d.message "Type mismatch" && has_sub d.message "email")
       (tc_diags "text"));
  check "compatible types (numeric column vs number ref) are not flagged"
    (not
       (List.exists
          (fun (d : Httui_lang.Analyze.diagnostic) ->
            has_sub d.message "Type mismatch")
          (tc_diags "integer")));
  (* the schema is looked up by the block's connection=, for a dialect fence
     and for a bare db fence alike *)
  let tc_connection fence =
    let asked = ref [] in
    let doc =
      "```http alias=req1\nGET /u\n```\n\n```" ^ fence
      ^ "\nSELECT * FROM t WHERE email = {{req1.response.body.id}}\n```\n"
    in
    let diags =
      Httui_lang.Analyze.diagnostics
        ~shapes:[ ("req1", tc_shape) ]
        ~sql_tables_for:(fun c ->
          asked := c :: !asked;
          tc_tables "text")
        (Httui_lang.Fence_scanner.scan doc)
    in
    ( !asked,
      List.exists
        (fun (d : Httui_lang.Analyze.diagnostic) ->
          has_sub d.message "Type mismatch")
        diags )
  in
  check "type check reads the schema of connection="
    (tc_connection "db-postgres connection=prod" = ([ "prod" ], true));
  check "type check runs in a bare db block"
    (tc_connection "db connection=dev" = ([ "dev" ], true));
  check "a db block without a connection has no schema to check against"
    (tc_connection "db-postgres" = ([], false));

  (* --- bare db and shell blocks --- *)
  let find_at doc needle =
    let n = String.length needle in
    let rec go i =
      if i + n > String.length doc then failwith ("not found: " ^ needle)
      else if String.sub doc i n = needle then i
      else go (i + 1)
    in
    go 0
  in
  let text_of doc (d : Httui_lang.Analyze.diagnostic) =
    String.sub doc d.start_ (d.stop_ - d.start_)
  in
  let bare_doc =
    "```db alias=q connection=dev\n\
     SELECT id FROM users\n\
     ```\n\n\
     ```http alias=a\n\
     GET /x/{{q.response.rows}}?n={{\n\
     ```\n"
  in
  let bare_blocks = Httui_lang.Fence_scanner.scan bare_doc in
  check "a ref to a bare db alias is in scope"
    (Httui_lang.Analyze.diagnostics bare_blocks = []);
  check "a bare db alias is offered with its fence lang"
    (Httui_lang.Analyze.completion_at bare_doc bare_blocks
       ~offset:(find_at bare_doc "?n={{" + 5)
    |> List.exists (fun (i : Httui_lang.Analyze.completion_item) ->
        i.label = "q" && i.block_lang = Some "db"));
  check "a bare db block is highlighted as SQL"
    (List.exists
       (fun (t : Httui_lang.Semantic_tokens.t) ->
         t.kind = Httui_lang.Semantic_tokens.Sql_keyword
         && String.sub bare_doc t.t_start (t.t_stop - t.t_start) = "SELECT")
       (Httui_lang.Semantic_tokens.of_blocks bare_blocks));
  check "db results keep the first-row view in a bare db block"
    (Httui_lang.Analyze.diagnostics
       ~shapes:
         [
           ( "q",
             S.Object_
               [
                 ( "results",
                   S.Array_
                     (Some
                        (S.Object_
                           [
                             ( "rows",
                               S.Array_
                                 (Some (S.Object_ [ ("id", S.Scalar "number") ]))
                             );
                           ])) );
               ] );
         ]
       (Httui_lang.Fence_scanner.scan
          "```db alias=q\n\
           SELECT 1\n\
           ```\n\n\
           ```http alias=a\n\
           GET /{{q.response.id}}\n\
           ```\n")
    = []);

  let shell_doc =
    "```shell alias=hi cwd=.\n\
     echo {{TOKEN}} {{ghost.id}} {{a.b}}\n\
     ```\n\n\
     ```http alias=req\n\
     GET \
     https://x.dev/{{hi.stdout}}?c={{hi.exit_code}}&p={{$prev.stdout}}&r={{hi.response.stderr}}\n\
     ```\n"
  in
  let shell_blocks = Httui_lang.Fence_scanner.scan shell_doc in
  let shell_shapes = [ ("hi", S.shell_result) ] in
  check "refs inside a shell command are analyzed"
    (match Httui_lang.Analyze.diagnostics shell_blocks with
    | [ d1; d2 ] ->
        text_of shell_doc d1 = "ghost"
        && text_of shell_doc d2 = "a"
        && d1.severity = Httui_lang.Analyze.Error
    | _ -> false);
  check "direct shell refs type-check against the recorded shape"
    (List.length
       (Httui_lang.Analyze.diagnostics ~shapes:shell_shapes shell_blocks)
    = 2);
  let shell_typo_doc =
    "```shell alias=hi\nls\n```\n\n```http alias=r\nGET /{{hi.stdot}}\n```\n"
  in
  check "a shell field typo warns with a suggestion"
    (match
       Httui_lang.Analyze.diagnostics ~shapes:shell_shapes
         (Httui_lang.Fence_scanner.scan shell_typo_doc)
     with
    | [ d ] ->
        d.severity = Httui_lang.Analyze.Warning
        && text_of shell_typo_doc d = "stdot"
        && has_sub d.message "did you mean 'stdout'?"
    | _ -> false);
  check "a shell alias without a recorded shape stays untyped"
    (Httui_lang.Analyze.diagnostics
       (Httui_lang.Fence_scanner.scan
          "```shell alias=hi\n\
           ls\n\
           ```\n\n\
           ```http alias=r\n\
           GET /{{hi.whatever.deep}}\n\
           ```\n")
    = []);
  let shell_compl_doc =
    "```shell alias=hi\nls\n```\n\n```http alias=r\nGET /{{hi.\n```\n"
  in
  let shell_compl_blocks = Httui_lang.Fence_scanner.scan shell_compl_doc in
  let shell_dot = find_at shell_compl_doc "{{hi." + 5 in
  let field_labels items =
    List.map (fun (i : Httui_lang.Analyze.completion_item) -> i.label) items
  in
  check "shell path completion offers the result fields before any run"
    (let ls =
       field_labels
         (Httui_lang.Analyze.completion_at shell_compl_doc shell_compl_blocks
            ~offset:shell_dot)
     in
     List.mem "stdout" ls && List.mem "exit_code" ls
     && List.mem "duration_ms" ls);
  check "shell path completion prefers the recorded shape"
    (field_labels
       (Httui_lang.Analyze.completion_at
          ~shapes:
            [
              ( "hi",
                S.Object_
                  [
                    ("stdout", S.Scalar "string"); ("custom", S.Scalar "number");
                  ] );
            ]
          shell_compl_doc shell_compl_blocks ~offset:shell_dot)
    = [ "stdout"; "custom" ]);
  let shell_ref_doc =
    "```http alias=req\nGET /u\n```\n\n```shell alias=hi\necho {{\n```\n"
  in
  check "ref completion works inside a shell command"
    (field_labels
       (Httui_lang.Analyze.completion_at
          ~env_keys:[ ("TOKEN", false) ]
          shell_ref_doc
          (Httui_lang.Fence_scanner.scan shell_ref_doc)
          ~offset:(find_at shell_ref_doc "echo {{" + 7))
    = [ "req"; "TOKEN" ]);
  check "hover on an env var inside a shell command"
    (match
       Httui_lang.Analyze.hover_at
         ~env_keys:[ ("TOKEN", true) ]
         shell_blocks
         ~offset:(find_at shell_doc "TOKEN")
     with
    | Some h -> has_sub h.markdown "environment variable"
    | None -> false);
  check "hover on a typed shell ref shows the field type and last value"
    (match
       Httui_lang.Analyze.hover_at ~shapes:shell_shapes
         ~values:
           [ ("hi", (V.Object_ [ ("stdout", V.String "ok") ], "success")) ]
         shell_blocks
         ~offset:(find_at shell_doc "stdout}}")
     with
    | Some h ->
        has_sub h.markdown "`string`"
        && has_sub h.markdown "last value: `\"ok\"`"
    | None -> false);
  check "$prev points at a shell block above"
    (match
       Httui_lang.Analyze.hover_at shell_blocks
         ~offset:(find_at shell_doc "$prev" + 1)
     with
    | Some h -> has_sub h.markdown "previous block" && has_sub h.markdown "'hi'"
    | None -> false);
  check "a value preview reads through the optional response segment"
    (V.resolve_direct
       ~response:(V.Object_ [ ("stderr", V.String "warn") ])
       [ "response"; "stderr" ]
    = Some (V.String "warn"));
  let shell_toks = Httui_lang.Semantic_tokens.of_blocks shell_blocks in
  let shell_tok kind text =
    List.exists
      (fun (t : Httui_lang.Semantic_tokens.t) ->
        t.kind = kind
        && String.sub shell_doc t.t_start (t.t_stop - t.t_start) = text)
      shell_toks
  in
  check "shell fence lang, info and alias declaration are tokens"
    (shell_tok Httui_lang.Semantic_tokens.Fence_lang "shell"
    && shell_tok Httui_lang.Semantic_tokens.Fence_info "cwd=."
    && shell_tok Httui_lang.Semantic_tokens.Alias "hi");
  check "refs inside a shell command are tokens"
    (shell_tok Httui_lang.Semantic_tokens.Env_var "TOKEN"
    && List.exists
         (fun (t : Httui_lang.Semantic_tokens.t) ->
           t.unresolved
           && String.sub shell_doc t.t_start (t.t_stop - t.t_start) = "ghost")
         shell_toks);
  check "a shell command carries no SQL or HTTP tokens"
    (let shell_body_end = find_at shell_doc "```\n\n```http" in
     List.for_all
       (fun (t : Httui_lang.Semantic_tokens.t) ->
         t.t_start >= shell_body_end
         ||
         match t.kind with
         | Httui_lang.Semantic_tokens.Sql_keyword | Sql_identifier | Sql_string
         | Sql_number | Sql_comment | Http_method | Http_header_name
         | Http_header_value ->
             false
         | _ -> true)
       shell_toks);

  (* only executable blocks declare aliases or carry analyzable refs *)
  let prose_doc =
    "```json alias=x\n\
     {\"v\": \"{{\"}\n\
     ```\n\n\
     ```http alias=a\n\
     GET /{{x.id}}\n\
     ```\n"
  in
  let prose_blocks = Httui_lang.Fence_scanner.scan prose_doc in
  check "an alias on a non-executable fence is not in scope"
    (match Httui_lang.Analyze.diagnostics prose_blocks with
    | [ d ] -> has_sub d.message "Unknown block alias 'x'"
    | _ -> false);
  check "no ref completion inside a non-executable fence"
    (Httui_lang.Analyze.completion_at prose_doc prose_blocks
       ~offset:(find_at prose_doc "\"{{" + 3)
    = []);
  check "no alias definition on a non-executable fence"
    ( Httui_lang.Analyze.symbol_at prose_blocks
        ~offset:(find_at prose_doc "x.id")
    |> function
      | Some s -> s.decl_range = None
      | None -> true );

  (* --- alias navigation reaches refs in prose, resolved like prose hover:
     the nearest aliased executable block above --- *)
  let nav_doc =
    "Early {{req1.response.a}}\n\n\
     ```http alias=req1\n\
     GET /u\n\
     ```\n\n\
     See {{req1.response.req1}} and {{$prev.body}}\n\n\
     ```json\n\
     {{req1.response.j}}\n\
     ```\n\n\
     ```text {{req1.response.f}}\n\
     x\n\
     ```\n\n\
     ```http alias=req2\n\
     GET /{{req1.response.id}}\n\
     ```\n\n\
     ```http alias=req1\n\
     GET /again\n\
     ```\n\n\
     Later {{req1.response.b}}\n"
  in
  let nav_blocks = Httui_lang.Fence_scanner.scan nav_doc in
  let nth_at needle k =
    let n = String.length needle in
    let rec go i k =
      if String.sub nav_doc i n = needle then
        if k = 0 then i else go (i + 1) (k - 1)
      else go (i + 1) k
    in
    go 0 k
  in
  let texts ranges =
    List.map (fun (s, e) -> (s, String.sub nav_doc s (e - s))) ranges
  in
  let first_decl = nth_at "alias=req1" 0 + 6 in
  let see_ref = nth_at "{{req1.response.req1}}" 0 + 2 in
  let req2_ref = nth_at "{{req1.response.id}}" 0 + 2 in
  (match
     Httui_lang.Analyze.symbol_at ~doc:nav_doc nav_blocks ~offset:first_decl
   with
  | Some sym ->
      check "references of an alias include its prose refs below it"
        (texts sym.ref_ranges = [ (see_ref, "req1"); (req2_ref, "req1") ]);
      check "rename never reaches a path segment named like the alias"
        (not (List.mem (see_ref + 14, "req1") (texts sym.ref_ranges)))
  | None ->
      check "references of an alias include its prose refs below it" false;
      check "rename never reaches a path segment named like the alias" false);
  check "a prose ref name resolves to the nearest declaration above"
    (match
       Httui_lang.Analyze.symbol_at ~doc:nav_doc nav_blocks ~offset:(see_ref + 1)
     with
    | Some sym ->
        sym.decl_range = Some (first_decl, first_decl + 4)
        && List.length sym.ref_ranges = 2
    | None -> false);
  let later_ref = nth_at "{{req1.response.b}}" 0 + 2 in
  let second_decl = nth_at "alias=req1" 1 + 6 in
  check "a redeclaration takes over the prose refs below it"
    (match
       Httui_lang.Analyze.symbol_at ~doc:nav_doc nav_blocks
         ~offset:(later_ref + 1)
     with
    | Some sym ->
        sym.decl_range = Some (second_decl, second_decl + 4)
        && sym.ref_ranges = [ (later_ref, later_ref + 4) ]
    | None -> false);
  check "a prose ref above every declaration resolves to nothing"
    (match
       Httui_lang.Analyze.symbol_at ~doc:nav_doc nav_blocks
         ~offset:(nth_at "{{req1.response.a}}" 0 + 3)
     with
    | Some sym -> sym.decl_range = None && sym.ref_ranges = []
    | None -> false);
  let prev_ref = nth_at "{{$prev" 0 + 2 in
  check "$prev in prose resolves to the previous aliased block"
    (match
       Httui_lang.Analyze.symbol_at ~doc:nav_doc nav_blocks
         ~offset:(prev_ref + 1)
     with
    | Some sym ->
        sym.decl_range = Some (first_decl, first_decl + 4)
        && sym.ref_ranges = [ (prev_ref, prev_ref + 5) ]
    | None -> false);
  check "without the document, prose refs stay out of navigation"
    (match Httui_lang.Analyze.symbol_at nav_blocks ~offset:first_decl with
    | Some sym -> sym.ref_ranges = [ (req2_ref, req2_ref + 4) ]
    | None -> false);

  (* --- refs to another note of the vault --- *)
  let module A = Httui_lang.Analyze in
  let contains_sub hay needle =
    let n = String.length needle in
    let rec go i =
      i + n <= String.length hay && (String.sub hay i n = needle || go (i + 1))
    in
    go 0
  in
  let one_block d = List.hd (Httui_lang.Fence_scanner.scan d) in
  (match
     Httui_lang.Refs.of_block
       (one_block
          "```http alias=x\n\
           GET /{{notes/api/auth.md/login.response.body}}\n\
           ```\n")
   with
  | [ r ] ->
      let doc =
        "```http alias=x\nGET /{{notes/api/auth.md/login.response.body}}\n```\n"
      in
      check "a note path is parsed off the ref"
        (match r.note with
        | Some n ->
            n.note_path = "notes/api/auth.md"
            && String.sub doc n.note_start (n.note_stop - n.note_start)
               = "notes/api/auth.md"
        | None -> false);
      check "the alias follows the note path"
        (r.name = "login"
        && String.sub doc r.name_start (r.name_stop - r.name_start) = "login"
        && r.local_text = "login.response.body"
        && r.text = "notes/api/auth.md/login.response.body"
        && List.length r.path_segments = 2)
  | _ -> check "a note path is parsed off the ref" false);
  check "a field named md is a plain ref"
    (match
       Httui_lang.Refs.of_block
         (one_block "```http\nGET /{{req.response.md}}\n```\n")
     with
    | [ r ] -> r.note = None && r.name = "req" && r.local_text = r.text
    | _ -> false);
  check "$prev never takes a note path"
    (Httui_lang.Refs.of_block
       (one_block "```http\nGET /{{a.md/$prev.body}}\n```\n")
    = []);

  let auth_blocks =
    Httui_lang.Fence_scanner.scan
      "```http alias=login\n\
       POST /login\n\
       ```\n\n\
       ```db alias=q\n\
       SELECT 1\n\
       ```\n\n\
       ```json alias=cfg\n\
       {}\n\
       ```\n"
  in
  let login_value =
    Httui_lang.Json_value.Object_
      [
        ("body", Object_ [ ("token", String "abc") ]); ("status", Number "200");
      ]
  in
  let note_of = function
    | "notes/api/auth.md" ->
        Some
          {
            A.note_blocks = auth_blocks;
            note_shapes = [ ("login", Httui_lang.Shape.of_value login_value) ];
            note_values = [ ("login", (login_value, "success")) ];
          }
    | "notes/ops/deploy.md" ->
        Some
          {
            A.note_blocks =
              Httui_lang.Fence_scanner.scan "```shell alias=build\nmake\n```\n";
            note_shapes = [];
            note_values = [];
          }
    | "auth.md" ->
        Some
          {
            A.note_blocks =
              Httui_lang.Fence_scanner.scan "```http alias=login\nGET /\n```\n";
            note_shapes = [];
            note_values = [];
          }
    | _ -> None
  in
  let notes =
    {
      A.self = "notes/me.md";
      lookup = note_of;
      entries =
        (function
        | "" -> [ ("auth.md", A.Note_entry); ("notes", A.Folder_entry) ]
        | "notes" ->
            [
              ("api", A.Folder_entry);
              ("me.md", A.Note_entry);
              ("ops", A.Folder_entry);
            ]
        | _ -> []);
    }
  in
  let xdoc =
    "```http alias=local\n\
     GET /\n\
     ```\n\n\
     ```http alias=x\n\
     GET /{{notes/api/auth.md/login.response.body.token}}\n\
     X-A: {{notes/api/nope.md/login.response}}\n\
     X-B: {{notes/api/auth.md/ghost.response}}\n\
     X-C: {{notes/me.md/local.response}}\n\
     X-D: {{notes/api/auth.md/login.body.token}}\n\
     X-E: {{notes/ops/deploy.md/build.stdout}}\n\
     X-F: {{notes/api/auth.md/q.response.results}}\n\
     X-G: {{notes/api/auth.md/login.response.body.tokn}}\n\
     X-H: {{auth.md/login.response.status}}\n\
     X-I: {{notes/api/auth.md/cfg.x}}\n\
     X-J: {{notes/api/auth.md/login}}\n\
     ```\n"
  in
  let xblocks = Httui_lang.Fence_scanner.scan xdoc in
  let at_text needle =
    let n = String.length needle in
    let rec go i = if String.sub xdoc i n = needle then i else go (i + 1) in
    go 0
  in
  let xdiags =
    A.diagnostics ~notes ~env_keys:[ ("BASE_URL", false) ] xblocks
    |> List.map (fun (d : A.diagnostic) ->
        (String.sub xdoc d.start_ (d.stop_ - d.start_), d.severity, d.message))
  in
  let diag_on text = List.find_opt (fun (t, _, _) -> t = text) xdiags in
  check "cross refs: one diagnostic per broken ref, none for valid ones"
    (List.length xdiags = 6);
  check "an unknown note is an error on its path"
    (match diag_on "notes/api/nope.md" with
    | Some (_, A.Error, m) -> contains_sub m "Unknown note 'notes/api/nope.md'"
    | _ -> false);
  check "an alias the note does not declare is an error on the alias"
    (match diag_on "ghost" with
    | Some (_, A.Error, m) ->
        contains_sub m "notes/api/auth.md declares no alias=ghost"
    | _ -> false);
  check "a path to this very note is an error that gives the local form"
    (match diag_on "notes/me.md" with
    | Some (_, A.Error, m) ->
        contains_sub m "points to this note"
        && contains_sub m "{{local.response}}"
    | _ -> false);
  check "an http target without response is an error with the fix"
    (List.exists
       (fun (_, sev, m) ->
         sev = A.Error
         && contains_sub m
              "Missing `response`: use \
               {{notes/api/auth.md/login.response.body.token}}")
       xdiags);
  check "a field typo against the other note's result is a warning"
    (match diag_on "tokn" with
    | Some (_, A.Warning, m) ->
        contains_sub m "'notes/api/auth.md/login.response.body'"
        && contains_sub m "did you mean 'token'"
    | _ -> false);
  check "an alias on a non-executable fence of the other note is unknown"
    (match diag_on "cfg" with Some (_, A.Error, _) -> true | _ -> false);
  check "shell targets are read directly, results not run yet are fine"
    (diag_on "notes/ops/deploy.md" = None
    && diag_on "build" = None
    && diag_on "auth.md" = None
    && not (List.exists (fun (t, _, _) -> t = "q" || t = "results") xdiags));
  check "a cross ref without a path is not an unknown variable"
    (not
       (List.exists (fun (_, _, m) -> contains_sub m "Unknown variable") xdiags));
  check "without a vault, refs to other notes stay unchecked"
    (A.diagnostics xblocks = []);

  let xhover ?(notes = notes) needle k =
    match A.hover_at ~doc:xdoc ~notes xblocks ~offset:(at_text needle + k) with
    | Some h -> h.markdown
    | None -> ""
  in
  let token_hover = xhover "token}}" 1 in
  check "hover on a field of another note's block types it, named by note"
    (contains_sub token_hover "**notes/api/auth.md/login.response.body.token**"
    && contains_sub token_hover "`string`"
    && contains_sub token_hover "last value: `\"abc\"`");
  let note_hover = xhover "notes/api/auth.md/login.response.body.token" 2 in
  check "hover on the note path names the block and its note"
    (contains_sub note_hover "block alias in `notes/api/auth.md`"
    && contains_sub note_hover "line 1"
    && contains_sub note_hover "```http");
  check "hover on a block with no saved result says so"
    (contains_sub
       (xhover "auth.md/login.response.status" 9)
       "no saved result yet");
  check "hover on an unknown note says so"
    (contains_sub (xhover "notes/api/nope.md" 3) "unknown note");
  check "hover on a path to this note gives the local form"
    (contains_sub (xhover "notes/me.md" 3) "write `{{local.response}}`");
  check "hover on a ref without response gives the fix"
    (contains_sub (xhover "login.body.token" 7) "missing `response`");
  check "hover without a vault still names the note"
    (match
       A.hover_at ~doc:xdoc xblocks ~offset:(at_text "notes/api/nope.md" + 3)
     with
    | Some h -> contains_sub h.markdown "`notes/api/nope.md`"
    | None -> false);

  let complete ?(notes = Some notes) typed =
    let d = "```http alias=x\nGET /{{" ^ typed ^ "\n```\n" in
    let offset =
      String.length "```http alias=x\nGET /{{" + String.length typed
    in
    A.completion_at ?notes d (Httui_lang.Fence_scanner.scan d) ~offset
  in
  let labels_of items =
    List.map (fun (i : A.completion_item) -> i.label) items
  in
  check "an empty ref offers the vault's top-level notes and folders"
    (List.map (fun (i : A.completion_item) -> (i.label, i.entry)) (complete "")
    = [ ("auth.md", Some A.Note_entry); ("notes", Some A.Folder_entry) ]);
  check "a folder path offers its entries, this note left out"
    (labels_of (complete "notes/") = [ "api"; "ops" ]
    && labels_of (complete "notes/o") = [ "api"; "ops" ]);
  let aliases = complete "notes/api/auth.md/" in
  check "a note path offers the note's aliases with their block type"
    (List.map
       (fun (i : A.completion_item) -> (i.label, i.block_lang, i.has_result))
       aliases
     = [ ("login", Some "http", true); ("q", Some "db", false) ]
    && labels_of (complete "notes/api/auth.md/lo") = [ "login"; "q" ]);
  check "an alias of another note completes its envelope"
    (labels_of (complete "notes/api/auth.md/login.") = [ "response"; "status" ]);
  check "fields of another note's result preview their value"
    (match complete "notes/api/auth.md/login.response.body." with
    | [ i ] -> i.label = "token" && i.value_hint = Some "\"abc\""
    | _ -> false);
  check "a shell block of another note completes before any run"
    (List.mem "stdout" (labels_of (complete "notes/ops/deploy.md/build.")));
  check "this note, unknown notes and escaping paths offer nothing"
    (complete "notes/me.md/" = []
    && complete "notes/nope.md/" = []
    && complete "notes/../" = []);
  check "without a vault a path offers nothing"
    (complete ~notes:None "notes/" = [] && complete ~notes:None "" = []);
  check "a typed path never offers this note's aliases"
    (let d = "```http alias=a\nGET /\n```\n\n```http alias=x\nGET /{{notes/" in
     A.completion_at ~notes d
       (Httui_lang.Fence_scanner.scan d)
       ~offset:(String.length d)
     |> List.for_all (fun (i : A.completion_item) -> i.label <> "a")
     && A.completion_at d
          (Httui_lang.Fence_scanner.scan d)
          ~offset:(String.length d)
        = []);

  let xtoks = Httui_lang.Semantic_tokens.of_blocks xblocks in
  let tok_text (t : Httui_lang.Semantic_tokens.t) =
    String.sub xdoc t.t_start (t.t_stop - t.t_start)
  in
  check "the note path is a Note token, its trailing slash left out"
    (List.exists
       (fun (t : Httui_lang.Semantic_tokens.t) ->
         t.kind = Httui_lang.Semantic_tokens.Note
         && tok_text t = "notes/api/auth.md")
       xtoks);
  check "the alias after a note path is a resolved Alias token"
    (List.exists
       (fun (t : Httui_lang.Semantic_tokens.t) ->
         t.kind = Httui_lang.Semantic_tokens.Alias
         && tok_text t = "build"
         && not t.unresolved)
       xtoks);

  let ndoc =
    "```http alias=login\n\
     GET /\n\
     ```\n\n\
     ```http alias=x\n\
     GET /{{login.response.a}}/{{auth.md/login.response.b}}\n\
     ```\n"
  in
  let nblocks = Httui_lang.Fence_scanner.scan ndoc in
  let nat needle =
    let n = String.length needle in
    let rec go i = if String.sub ndoc i n = needle then i else go (i + 1) in
    go 0
  in
  check "local navigation leaves refs to other notes alone"
    (match A.symbol_at ~doc:ndoc nblocks ~offset:(nat "login\n") with
    | Some sym ->
        sym.ref_ranges
        = [ (nat "login.response.a", nat "login.response.a" + 5) ]
    | None -> false);
  check "a ref to another note is not a local symbol"
    (A.symbol_at ~doc:ndoc nblocks ~offset:(nat "login.response.b" + 1) = None);
  check "cross_ref_at finds the note and alias from either span"
    (A.cross_ref_at ~doc:ndoc nblocks ~offset:(nat "auth.md/" + 1)
     = Some ("auth.md", "login")
    && A.cross_ref_at ~doc:ndoc nblocks ~offset:(nat "login.response.b" + 2)
       = Some ("auth.md", "login")
    && A.cross_ref_at ~doc:ndoc nblocks ~offset:(nat "response.b" + 1) = None
    && A.cross_ref_at ~doc:ndoc nblocks ~offset:(nat "login.response.a") = None
    );

  let module P = Httui_lang.Vault_path in
  let marker d = d = "/home/x/vault/envs" in
  check "the vault root is the client's root or the marker's folder"
    (P.root ~client_root:(Some "/home/x/vault/")
       ~is_dir:(fun _ -> false)
       "/home/x/vault/a/b.md"
     = Some "/home/x/vault"
    && P.root ~client_root:None ~is_dir:marker "/home/x/vault/a/b.md"
       = Some "/home/x/vault"
    && P.root ~client_root:None ~is_dir:(fun _ -> false) "/home/x/vault/b.md"
       = None);
  check "note paths must stay inside the vault"
    (P.safe_segments "notes/api/auth.md" = Some [ "notes"; "api"; "auth.md" ]
    && P.safe_segments "../x.md" = None
    && P.safe_segments "a/./x.md" = None
    && P.safe_segments "a//x.md" = None
    && P.safe_segments "C:/x.md" = None
    && P.safe_segments "a\\b.md" = None);

  if !failures > 0 then exit 1
