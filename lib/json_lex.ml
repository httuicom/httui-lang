(* Lexical JSON highlighting for request bodies: keys, strings, numbers,
   the true/false/null literals and structural punctuation. Lenient on
   purpose — a body being typed is rarely valid JSON, and a lexer never
   fails: text it does not recognize simply yields no token. Strings do
   not span lines, so an unterminated quote stops at the end of its line. *)

type kind = Key | String_ | Number | Literal | Punctuation
type token = { start_ : int; stop_ : int; kind : kind }

let is_digit c = c >= '0' && c <= '9'
let is_alpha c = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')

(* tokens of [text], offsets shifted by [base] *)
let tokens ?(base = 0) text =
  let n = String.length text in
  let out = ref [] in
  let emit s e kind =
    out := { start_ = base + s; stop_ = base + e; kind } :: !out
  in
  let rec skip_while p i =
    if i < n && p text.[i] then skip_while p (i + 1) else i
  in
  let rec go i =
    if i >= n then ()
    else
      match text.[i] with
      | '"' ->
          let rec close j =
            if j >= n || text.[j] = '\n' then j
            else if text.[j] = '\\' then close (j + 2)
            else if text.[j] = '"' then j + 1
            else close (j + 1)
          in
          let e = min n (close (i + 1)) in
          (* a string followed by a colon is an object key *)
          let next = skip_while (fun c -> c = ' ' || c = '\t') e in
          emit i e (if next < n && text.[next] = ':' then Key else String_);
          go e
      | '-' | '0' .. '9' ->
          let e = skip_while is_digit (i + 1) in
          let e =
            if e < n && text.[e] = '.' then skip_while is_digit (e + 1) else e
          in
          let e =
            if e < n && (text.[e] = 'e' || text.[e] = 'E') then
              let e = e + 1 in
              let e =
                if e < n && (text.[e] = '+' || text.[e] = '-') then e + 1 else e
              in
              skip_while is_digit e
            else e
          in
          (* a lone minus is not a number *)
          if e > i + 1 || text.[i] <> '-' then emit i e Number;
          go e
      | c when is_alpha c ->
          let e = skip_while (fun c -> is_alpha c || is_digit c || c = '_') i in
          (match String.sub text i (e - i) with
          | "true" | "false" | "null" -> emit i e Literal
          | _ -> ());
          go e
      | '{' | '}' | '[' | ']' | ',' | ':' ->
          emit i (i + 1) Punctuation;
          go (i + 1)
      | _ -> go (i + 1)
  in
  go 0;
  List.rev !out

(* a body is highlighted as JSON when it opens like a JSON document *)
let looks_like_json text =
  match String.trim text with "" -> false | t -> t.[0] = '{' || t.[0] = '['
