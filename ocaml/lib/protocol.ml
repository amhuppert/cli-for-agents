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

(* Yojson also accepts OCaml identifiers, comments, nonfinite numbers and
   trailing commas. Only JSON lexical forms are valid at a CLI boundary. *)
let parse_json s =
  let lexeme = Str.regexp {|true\|false\|null|} in
  let number = Str.regexp {|-?\(0\|[1-9][0-9]*\)\(\.[0-9]+\)?\([eE][+-]?[0-9]+\)?|} in
  let n = String.length s in
  let invalid i =
    let prefix = String.sub s 0 i in
    let line = 1 + String.fold_left (fun l c -> if c = '\n' then l + 1 else l) 0 prefix in
    let column = i - Option.value ~default:(-1) (String.rindex_opt prefix '\n') in
    raise
      (Contract_error (Printf.sprintf "Invalid JSON at line %d column %d." line column))
  in
  let rec string i =
    if i >= n then invalid n;
    match s.[i] with
    | '"' -> i + 1
    | '\\' when i + 1 < n && String.contains "\"\\/bfnrtu" s.[i + 1] -> string (i + 2)
    | c when Char.code c < 32 || c = '\\' -> invalid i
    | _ -> string (i + 1)
  in
  let rec scan comma quoted i =
    if i < n then
      match s.[i] with
      | ' ' | '\t' | '\r' | '\n' -> scan comma quoted (i + 1)
      | ',' -> scan true false (i + 1)
      | (']' | '}') when comma -> invalid i
      | ':' when not quoted -> invalid i
      | '[' | '{' | ']' | '}' | ':' -> scan false false (i + 1)
      | '"' -> scan false true (string (i + 1))
      | _ when Str.string_match lexeme s i || Str.string_match number s i ->
          scan false false (Str.match_end ())
      | _ -> invalid i
  in
  scan false false 0;
  let value =
    try Yojson.Basic.from_string s
    with Yojson.Json_error m ->
      if Str.string_match (Str.regexp {|Line \([0-9]+\), bytes? \([0-9]+\)|}) m 0 then
        raise
          (Contract_error
             ("Invalid JSON at line " ^ Str.matched_group 1 m ^ " column "
            ^ Str.matched_group 2 m ^ "."))
      else raise (Contract_error "Invalid JSON syntax.")
  in
  check_json value;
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

let page ?total ?more items =
  let returned = List.length items in
  let total =
    match total with
    | None -> obj [ ("kind", str "unknown") ]
    | Some n ->
        natural n;
        check (n >= returned && (more = None || n > returned)) "Inconsistent page total.";
        obj [ ("kind", str "known"); ("count", `Int n) ]
  in
  List.iter check_json items;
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
