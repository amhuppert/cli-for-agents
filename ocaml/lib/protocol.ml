type json = Yojson.Basic.t

exception Contract_error of string

module Limits = struct
  let default_output = 32768
  let minimum_output = 8192
  let outcome = 256
  let summary = 512
  let references = 1024
  let instruction = 1024
  let reminders = 1024
  let recovery = 1024
  let manifest = 2048
  let payload_examples = 4096
  let detail_lines = 4
  let detail_bytes = 2048
  let page_reserve = 4096
end

let check ok message = if not ok then raise (Contract_error message)
let safe_int n = n >= -9007199254740991 && n <= 9007199254740991
let natural n = check (safe_int n && n >= 0) "Expected a nonnegative safe integer."
let unique xs = List.length xs = List.length (List.sort_uniq compare xs)

let matches pattern s =
  Str.string_match (Str.regexp pattern) s 0 && Str.match_end () = String.length s

let valid_name s = matches "[a-z][a-z0-9]*\\(-[a-z0-9]+\\)*" s
let name s = check (valid_name s) ("Invalid name " ^ s)

let command_path s =
  let parts = String.split_on_char ' ' s in
  List.iter name parts;
  check
    (not (List.mem (List.hd parts) [ "help"; "version"; "exit-codes" ]))
    "Reserved route."

let fold_utf8 f zero s =
  let rec loop a i =
    if i = String.length s then a
    else
      let u = String.get_utf_8_uchar s i in
      check (Uchar.utf_decode_is_valid u) "Invalid UTF-8.";
      loop (f a (Uchar.to_int (Uchar.utf_decode_uchar u))) (i + Uchar.utf_decode_length u)
  in
  loop zero 0

let control n = n < 32 || (127 <= n && n <= 159)

let space = function
  | 9 | 10 | 11 | 12 | 13 | 32 | 160 | 0x1680 | 0x2028 | 0x2029 | 0x202f | 0x205f | 0x3000
  | 0xfeff ->
      true
  | n -> 0x2000 <= n && n <= 0x200a

let token s =
  fold_utf8 (fun () n -> check (not (control n)) "Unexpected control character.") () s

let text s =
  token s;
  check (fold_utf8 (fun any n -> any || not (space n)) false s) "Expected nonempty text."

let identifier s =
  text s;
  check (fold_utf8 (fun good n -> good && not (space n)) true s) "Invalid identifier."

let str s : json = `String s
let strings xs : json = `List (List.map str xs)
let obj xs : json = `Assoc xs
let opt k f = function None -> [] | Some x -> [ (k, f x) ]
let compact = Yojson.Basic.to_string ~std:true
let size x = String.length (compact x)
let limit max value = check (size value <= max) "Serialized JSON exceeds its byte limit."

let summary s =
  text s;
  limit Limits.summary (str s)

let bounded s fallback =
  try
    summary s;
    s
  with Contract_error _ -> fallback

let hash s = Digestif.SHA256.(to_hex (digest_string s))

let rec check_json : json -> unit = function
  | `Float f -> check (Float.is_finite f) "Nonfinite number."
  | `String s -> check (String.is_valid_utf_8 s) "Invalid UTF-8."
  | `List xs -> List.iter check_json xs
  | `Assoc pairs ->
      check (unique (List.map fst pairs)) "Duplicate JSON field.";
      List.iter
        (fun (k, v) ->
          check_json (str k);
          check_json v)
        pairs
  | _ -> ()

(* Keep only known syntax labels. Parser messages may include source bytes.
   Yojson reports a zero-based byte position, while the CLI counts UTF-16 units
   from one, as in src/internal/local-input.ts. *)
let syntax_error reason = raise (Contract_error ("is not valid JSON: " ^ reason ^ "."))
let unexpected () = syntax_error "Unexpected token"
let unfinished () = syntax_error "Unexpected end of JSON input"

let located reason line prefix =
  let column = fold_utf8 (fun n u -> n + if u > 65535 then 2 else 1) 1 prefix in
  syntax_error (Printf.sprintf "%s at line %d column %d" reason line column)

let json_error s m =
  if m = "Blank input data" then unfinished ();
  let location = Str.regexp {|Line \([0-9]+\), bytes? \([0-9]+\).*|} in
  if not (Str.string_match location m 0) then unexpected ();
  let line = int_of_string (Str.matched_group 1 m) in
  let offset = int_of_string (Str.matched_group 2 m) in
  let detail = String.sub m (Str.match_end ()) (String.length m - Str.match_end ()) in
  let starts prefix = String.starts_with ~prefix:("\n" ^ prefix) detail in
  if starts "Unexpected end" then unfinished ();
  let reason =
    if starts "Expected ',' or '}'" then "Expected ',' or '}' after property value"
    else if starts "Expected ',' or ']'" then "Expected ',' or ']' after array element"
    else if starts "Expected ':'" then "Expected ':' after property name"
    else unexpected ()
  in
  match List.nth_opt (String.split_on_char '\n' s) (line - 1) with
  | Some row when offset <= String.length row ->
      located reason line (String.sub row 0 offset)
  | _ -> unexpected ()

let wtf8 u =
  String.init 3 (function
    | 0 -> Char.chr (0xe0 lor (u lsr 12))
    | 1 -> Char.chr (0x80 lor ((u lsr 6) land 0x3f))
    | _ -> Char.chr (0x80 lor (u land 0x3f)))

(* JavaScript enumerates array-index keys numerically, then other keys in
   insertion order. Match JSON.parse before adding text, including its binary64
   interpretation of integers beyond the safe range. Raw --file hashes still
   use the original bytes. *)
let payload_object pairs =
  let index key =
    match int_of_string_opt key with
    | Some n when n >= 0 && n < 4294967295 && string_of_int n = key -> n
    | _ -> max_int
  in
  obj (List.stable_sort (fun (a, _) (b, _) -> compare (index a) (index b)) pairs)

let rec from_json : Yojson.Safe.t -> json = function
  | `Assoc fields -> payload_object (List.map (fun (k, v) -> (k, from_json v)) fields)
  | `List xs -> `List (List.map from_json xs)
  | `Intlit s -> `Float (float_of_string s)
  | `Int n when not (safe_int n) -> `Float (float_of_int n)
  | scalar -> Yojson.Safe.to_basic scalar

(* Yojson also accepts OCaml identifiers, comments, nonfinite numbers and
   trailing commas. Only JSON lexical forms are valid at a CLI boundary.
   Isolated surrogate escapes are legal in Ecma reply data. Decode them to
   the same internal units as the writer. Require strict UTF-8 on the wire
   itself, and keep the ordinary application payload boundary strict. *)
let parse_json ?check_ecma s =
  check (String.is_valid_utf_8 s) "Invalid UTF-8.";
  let parse raw =
    try from_json (Yojson.Safe.from_string raw)
    with Yojson.Json_error m -> json_error s m
  in
  let rewritten = Buffer.create 0 and copied = ref 0 in
  let lexeme = Str.regexp {|true\|false\|null|} in
  let number = Str.regexp {|-?\(0\|[1-9][0-9]*\)\(\.[0-9]+\)?\([eE][+-]?[0-9]+\)?|} in
  let unit range = {|\\u[dD]|} ^ range ^ "[a-fA-F0-9][a-fA-F0-9]" in
  let pair = Str.regexp (unit "[89aAbB]" ^ unit "[c-fC-F]") in
  let surrogate = Str.regexp (unit "[89a-fA-F]") in
  let n = String.length s in
  let rec string i =
    if i >= n then unfinished ();
    match s.[i] with
    | '"' -> i + 1
    | '\\' when Str.string_match pair s i -> string (i + 12)
    | '\\' when Str.string_match surrogate s i ->
        check (Option.is_some check_ecma) "Unpaired Unicode surrogate.";
        Buffer.add_substring rewritten s !copied (i - !copied);
        Buffer.add_string rewritten (wtf8 (int_of_string ("0x" ^ String.sub s (i + 2) 4)));
        copied := i + 6;
        string !copied
    | '\\' when i + 1 < n && String.contains "\"\\/bfnrtu" s.[i + 1] -> string (i + 2)
    | c when Char.code c < 32 || c = '\\' -> unexpected ()
    | _ -> string (i + 1)
  in
  let rec scan scopes comma quoted i =
    if i < n then
      match s.[i] with
      | ' ' | '\t' | '\r' | '\n' -> scan scopes comma quoted (i + 1)
      | c when comma && c <> '"' && List.nth_opt scopes 0 = Some '{' ->
          let before = String.split_on_char '\n' (String.sub s 0 i) in
          located "Expected double-quoted property name" (List.length before)
            (List.hd (List.rev before))
      | ']' when comma -> unexpected ()
      | ',' -> scan scopes true false (i + 1)
      | ':' when not quoted -> unexpected ()
      | ('[' | '{') as c -> scan (c :: scopes) false false (i + 1)
      | ']' | '}' ->
          scan (match scopes with [] -> [] | _ :: rest -> rest) false false (i + 1)
      | ':' -> scan scopes false false (i + 1)
      | '"' -> scan scopes false true (string (i + 1))
      | _ when Str.string_match lexeme s i || Str.string_match number s i ->
          scan scopes false false (Str.match_end ())
      | _ ->
          (* A missing separator can precede the bad token. Prefer its location. *)
          ignore (parse s);
          unexpected ()
  in
  scan [] false false 0;
  let raw, validate =
    match check_ecma with
    | Some validate when !copied > 0 ->
        Buffer.add_substring rewritten s !copied (n - !copied);
        (Buffer.contents rewritten, validate)
    | _ -> (s, check_json)
  in
  let value = parse raw in
  validate value;
  value

let media_type s =
  let word = "[A-Za-z0-9_!#$%&'*+.^`|~-]+" in
  let quoted = {|"\([^"\\]\|\\.\)*"|} in
  check
    (String.length s <= 127
    && String.for_all (fun c -> c >= ' ' && c <= '~') s
    && matches
         (word ^ "/" ^ word ^ "\\(; *" ^ word ^ "=\\(" ^ word ^ "\\|" ^ quoted ^ "\\)\\)*")
         s)
    "Invalid media type."

type read
type write

type 'mode invocation = {
  path : string;
  writes : bool;
  args : string list;
  flags : (string * json) list;
  passthrough : string list option;
}

let invocation_json r =
  obj
    ([
       ("path", str r.path);
       ("effects", str (if r.writes then "write" else "read"));
       ("args", strings r.args);
       ("flags", obj r.flags);
     ]
    @ opt "passthrough" strings r.passthrough)

let argv r =
  let flag k = function
    | `Bool true -> "--" ^ k
    | `String s -> "--" ^ k ^ "=" ^ s
    | v -> "--" ^ k ^ "=" ^ compact v
  in
  String.split_on_char ' ' r.path
  @ List.concat_map
      (fun (k, v) -> match v with `List vs -> List.map (flag k) vs | v -> [ flag k v ])
      r.flags
  @ (if r.args <> [] && r.passthrough = None then [ "--" ] else [])
  @ r.args
  @ match r.passthrough with None | Some [] -> [] | Some xs -> "--" :: xs

let render_invocation ~executable r =
  text executable;
  let quote ?(force = false) s =
    if (not force) && matches "[A-Za-z0-9_@%+=:,./-]+" s then s
    else "'" ^ String.concat "'\\''" (String.split_on_char '\'' s) ^ "'"
  in
  let force =
    String.contains executable '='
    || List.mem executable
         [
           "if";
           "then";
           "else";
           "elif";
           "fi";
           "do";
           "done";
           "case";
           "esac";
           "while";
           "until";
           "for";
           "in";
           "time";
           "function";
           "select";
           "coproc";
         ]
  in
  String.concat " " (quote ~force executable :: List.map (fun s -> quote s) (argv r))

let page_json ?total ?more items =
  let returned = List.length items in
  let total =
    match total with
    | None -> obj [ ("kind", str "unknown") ]
    | Some n -> obj [ ("kind", str "known"); ("count", `Int n) ]
  in
  obj
    [
      ("items", `List items);
      ( "omission",
        obj
          ([
             ("truncated", `Bool (Option.is_some more));
             ("returned", `Int returned);
             ("total", total);
           ]
          @ opt "reveal" invocation_json more) );
    ]

let page ?total ?more items =
  let returned = List.length items in
  Option.iter
    (fun n ->
      natural n;
      check (n >= returned && (more = None || n > returned)) "Inconsistent page total.")
    total;
  List.iter check_json items;
  page_json ?total ?more items

let elide ~max_bytes ~reveal value =
  natural max_bytes;
  check_json value;
  let n = size value in
  if n <= max_bytes then value
  else
    obj [ ("elided", `Bool true); ("bytes", `Int n); ("reveal", invocation_json reveal) ]

type exit_class = Failed | Usage | Connection | Version

let exit_class = function
  | Failed -> "failed"
  | Usage -> "usage"
  | Connection -> "connection"
  | Version -> "version"

let exit_code = function Failed -> 1 | Usage -> 2 | Connection -> 3 | Version -> 4

type error_kind = { code : string; classification : exit_class; description : string }

let kind code classification description = { code; classification; description }

let usage =
  kind "KERNEL_USAGE" Usage "The invocation does not match the declared CLI contract."

let contract =
  kind "KERNEL_CONTRACT" Failed
    "An application or protocol value violated its declared contract."

let input =
  kind "KERNEL_INPUT" Usage "Local file, JSON or schema input could not be validated."

let cancelled = kind "KERNEL_CANCELLED" Failed "The operation was cancelled."

let handler =
  kind "KERNEL_HANDLER" Failed "The handler did not return an acknowledged outcome."

let acquisition =
  kind "KERNEL_CONTEXT" Connection
    "The required application context could not be acquired."

let guidance =
  kind "KERNEL_GUIDANCE" Failed "Required guidance conflicted or could not be collected."

let output =
  kind "KERNEL_OUTPUT" Failed "The bounded response could not be rendered or delivered."

let release =
  kind "KERNEL_RELEASE" Failed "The application context could not be released."

let kernel =
  [ usage; contract; input; cancelled; handler; acquisition; guidance; output; release ]

let find_code catalog code = List.find_opt (fun k -> k.code = code) catalog

let error_kind code cls description =
  identifier code;
  summary code;
  summary description;
  check (find_code kernel code = None) "Reserved error code.";
  kind code cls description

type path_part = Key of string | Index of int
type issue = { tag : string; detail : string; at : path_part list option }

let issue ?path tag detail =
  identifier tag;
  summary tag;
  summary detail;
  Option.iter
    (List.iter (function Key k -> check_json (str k) | Index i -> natural i))
    path;
  { tag; detail; at = path }

let path_json parts =
  `List (List.map (function Key k -> str k | Index i -> `Int i) parts)

let issue_json i =
  obj ([ ("code", str i.tag); ("message", str i.detail) ] @ opt "path" path_json i.at)

type error = {
  kind : error_kind;
  message : string;
  why : string;
  issues : issue list;
  details : json option;
  continuation : read invocation option;
}

let error ?why ?(issues = []) ?details ?continuation kind message =
  summary message;
  Option.iter summary why;
  Option.iter check_json details;
  limit Limits.references (obj (opt "continuation" invocation_json continuation));
  {
    kind;
    message;
    why = Option.value ~default:kind.description why;
    issues;
    details;
    continuation;
  }

let diagnostic ?why ?issues ?details kind =
  error ?why ?issues ?details kind kind.description

exception Refused of error

let fail_input ?why message = raise (Refused (error ?why input message))

type outcome = { state : string; id : string option; reason : string option }

let outcome_json x =
  obj ([ ("state", str x.state) ] @ opt "id" str x.id @ opt "reason" str x.reason)

let outcome ?id ?reason state =
  text state;
  Option.iter text id;
  Option.iter text reason;
  let x = { state; id; reason } in
  limit Limits.outcome (outcome_json x);
  x

type recovery = (string * string) list

let recovery_json refs =
  obj
    [
      ("kind", str "reported");
      ( "references",
        `List
          (List.map (fun (kind, id) -> obj [ ("kind", str kind); ("id", str id) ]) refs)
      );
    ]

let recovery first rest =
  let refs = first :: rest in
  List.iter
    (fun (k, id) ->
      identifier k;
      identifier id)
    refs;
  limit Limits.recovery (recovery_json refs);
  refs

type operation =
  | Read_only
  | Unapplied
  | Acknowledged of recovery
  | Uncertain of recovery
  | Unacknowledged of { command_path : string; payload_hash : string option }

let effect_name = function
  | Read_only -> "read"
  | Unapplied -> "not_applied"
  | Acknowledged _ -> "applied"
  | _ -> "unknown"

let recovery_of = function
  | Read_only | Unapplied -> None
  | Acknowledged r | Uncertain r -> Some (recovery_json r)
  | Unacknowledged { command_path; payload_hash } ->
      Some
        (obj
           ([
              ("kind", str "unknown_acknowledgment");
              ("commandPath", str command_path);
              ("advice", str "inspect_before_retry");
            ]
           @ opt "payloadHash" str payload_hash))

type format = Text | Json
type run_result = { stdout : string; stderr : string; exit_code : int; envelope : json }
type policy = { directory : string; forbidden_roots : string list }
type source = Argument | Flag | Global | Payload
type origin = { source : source; name : string; path : string }
