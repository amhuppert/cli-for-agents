open Protocol

type kind =
  | String of int option * int option
  | Integer of int option * int option
  | Bool
  | Enum of string list
  | Pattern of string * string * (string -> bool)
  | Url
  | Id of string
  | File of int
  | Destination

type 'a value = { kind : kind; convert : string -> 'a }

type descriptor = {
  name : string;
  description : string;
  shape : kind;
  source : source;
  secret : bool;
  env : string option;
  file_max : int option;
  required : bool;
  many : bool;
  default : string option;
}

type 'a field = { info : descriptor; value : 'a value }

(* The same declaration makes the inventory and the projection into a
   handler's OCaml type. Files are replaced by their contents before projection. *)
type values = { get : source -> string -> string list; pass : string list }
type 'a t = { fields : descriptor list; passthrough : bool; project : values -> 'a }

let pure x = { fields = []; passthrough = false; project = (fun _ -> x) }
let ( let+ ) a f = { a with project = (fun v -> f (a.project v)) }

let ( and+ ) a b =
  check (not (a.passthrough && b.passthrough)) "Duplicate passthrough.";
  {
    fields = a.fields @ b.fields;
    passthrough = a.passthrough || b.passthrough;
    project = (fun v -> (a.project v, b.project v));
  }

let passthrough = { fields = []; passthrough = true; project = (fun v -> v.pass) }

let bounds lo hi =
  match (lo, hi) with Some l, Some h -> check (l <= h) "Reversed bounds." | _ -> ()

let string ?min_length ?max_length () =
  Option.iter natural min_length;
  Option.iter natural max_length;
  bounds min_length max_length;
  { kind = String (min_length, max_length); convert = Fun.id }

let integer ?min ?max () =
  List.iter
    (fun n -> check (safe_int n) "Invalid integer bound.")
    (List.filter_map Fun.id [ min; max ]);
  bounds min max;
  { kind = Integer (min, max); convert = int_of_string }

let bool = { kind = Bool; convert = bool_of_string }

let enum values =
  let keys = List.map fst values in
  check (keys <> [] && unique keys) "Expected nonempty unique choices.";
  List.iter text keys;
  { kind = Enum keys; convert = (fun s -> List.assoc s values) }

let matching ~description ~pattern accepts =
  text description;
  text pattern;
  { kind = Pattern (pattern, description, accepts); convert = Fun.id }

let pattern ~description source =
  let re =
    try Str.regexp source with Failure _ -> raise (Contract_error "Invalid pattern.")
  in
  matching ~description ~pattern:source (fun s ->
      Str.string_match re s 0 && Str.match_end () = String.length s)

let url = { kind = Url; convert = Fun.id }

let id ~domain =
  identifier domain;
  { kind = Id domain; convert = Fun.id }

let file ~max_bytes =
  natural max_bytes;
  { kind = File max_bytes; convert = Fun.id }

let reserved = [ "json"; "help"; "version"; "file"; "out" ]

let field ?(secret = false) ?env ?file_max source key description value =
  name key;
  text description;
  if source = Flag then check (not (List.mem key reserved)) "Reserved flag.";
  check (source <> Argument || value.kind <> Bool) "Boolean positional argument.";
  let secret = secret || env <> None in
  Option.iter
    (fun k -> check (matches "[A-Za-z_][A-Za-z0-9_]*" k) "Invalid credential name.")
    env;
  Option.iter natural file_max;
  check
    (match value.kind with String _ -> true | _ -> env = None && file_max = None)
    "Credentials and file alternatives require text.";
  check ((not secret) || file_max = None) "Secret file alternative.";
  let info =
    {
      name = key;
      description;
      shape = value.kind;
      source;
      secret;
      env;
      file_max;
      required = false;
      many = false;
      default = None;
    }
  in
  { info; value }

let arg k d v = field Argument k d v
let flag ?secret ?env ?file_max k d v = field ?secret ?env ?file_max Flag k d v
let length = fold_utf8 (fun n u -> n + if u > 65535 then 2 else 1) 0

let within lo hi x =
  Option.fold ~none:true ~some:(fun n -> x >= n) lo
  && Option.fold ~none:true ~some:(fun n -> x <= n) hi

let valid_port port =
  port = ""
  || matches "[0-9]+" port
     && match int_of_string_opt port with Some n -> n <= 65535 | None -> false

let valid_authority authority =
  let host =
    match String.rindex_opt authority '@' with
    | None -> authority
    | Some i -> String.sub authority (i + 1) (String.length authority - i - 1)
  in
  if host = "" then false
  else if host.[0] = '[' then
    match String.index_opt host ']' with
    | None -> false
    | Some i ->
        let ip = String.sub host 1 (i - 1) in
        let tail = String.sub host (i + 1) (String.length host - i - 1) in
        String.contains ip ':'
        && (try
              ignore (Unix.inet_addr_of_string ip);
              true
            with Failure _ -> false)
        && (tail = ""
           || (tail.[0] = ':' && valid_port (String.sub tail 1 (String.length tail - 1)))
           )
  else
    let valid_name name =
      name <> "" && not (String.exists (fun c -> String.contains "[]\\<>{}^|" c) name)
    in
    match String.split_on_char ':' host with
    | [ name ] -> valid_name name
    | [ name; port ] -> valid_name name && valid_port port
    | _ -> false

let absolute_url s =
  let re = Str.regexp "[A-Za-z][A-Za-z0-9+.-]*:" in
  if
    (not (Str.string_match re s 0))
    || String.exists (fun c -> Char.code c <= 32 || c = '\127') s
  then false
  else
    let i = Str.match_end () in
    let scheme = String.lowercase_ascii (String.sub s 0 (i - 1)) in
    let web = List.mem scheme [ "http"; "https"; "ftp"; "ws"; "wss" ] in
    if String.length s < i + 2 || String.sub s i 2 <> "//" then not web
    else
      let stop =
        try Str.search_forward (Str.regexp "[/?#]") s (i + 2)
        with Not_found -> String.length s
      in
      let authority = String.sub s (i + 2) (stop - i - 2) in
      ((not web) && authority = "") || valid_authority authority

let accepts kind s =
  String.is_valid_utf_8 s
  && (not (String.contains s '\000'))
  &&
  match kind with
  | String (lo, hi) -> within lo hi (length s)
  | Integer (lo, hi) -> (
      matches "[+-]?[0-9]+" s
      &&
      match int_of_string_opt s with
      | Some i -> safe_int i && within lo hi i
      | _ -> false)
  | Bool -> s = "true" || s = "false"
  | Enum choices -> List.mem s choices
  | Pattern (_, _, matches) -> matches s
  | Url -> absolute_url s
  | Id _ -> (
      try
        identifier s;
        true
      with Contract_error _ -> false)
  | File _ | Destination -> s <> ""

let scalar kind s =
  match kind with
  | Integer _ -> `Int (int_of_string s)
  | Bool -> `Bool (bool_of_string s)
  | _ -> str s

let suffix prefix = function None -> "" | Some n -> prefix ^ string_of_int n

let expected = function
  | Integer (lo, hi) -> "a safe integer" ^ suffix " >= " lo ^ suffix " <= " hi
  | String (lo, hi) ->
      "text" ^ suffix " with length >= " lo ^ suffix " with length <= " hi
  | Bool -> "true or false"
  | Enum choices ->
      "one of " ^ String.concat ", " (List.map (fun s -> compact (str s)) choices)
  | Pattern (_, desc, _) -> desc
  | Url -> "an absolute URL"
  | Id domain -> "a valid " ^ domain ^ " identifier"
  | File _ | Destination -> "a nonempty file path"

let term ?(required = false) ?(many = false) ?default field combine =
  let d = { field.info with required; many; default } in
  (match d.shape with
  | File _ ->
      check ((not many) && default = None) "A file input cannot repeat or have a default."
  | Bool -> check (not many) "Booleans cannot repeat."
  | _ -> ());
  check
    ((not many) || (d.env = None && d.file_max = None))
    "Repeated credential or file alternative.";
  Option.iter
    (fun s ->
      check ((not d.secret) && d.file_max = None && accepts d.shape s) "Invalid default.")
    default;
  let project v =
    let xs = v.get d.source d.name in
    let xs = if xs = [] then Option.to_list d.default else xs in
    combine (List.map field.value.convert xs)
  in
  { fields = [ d ]; passthrough = false; project }

let required f = term ~required:true f List.hd
let optional f = term f (function [] -> None | x :: _ -> Some x)
let default s f = term ~default:s f List.hd
let many ?required f = term ?required ~many:true f Fun.id

type payload_info = {
  max_bytes : int;
  examples : (json * string) list;
  schema : string list option;
  text_input : (string * string * string) option;
}

type level_info = { level_name : string; selectors : string list; artifact : bool }
type output = Bounded | Artifact | Binary
type role = Declared | Alternative of string | Selector | Framework | Payload_field
type flag_spec = { desc : descriptor; role : role }

type model = {
  flags : flag_spec list;
  args : descriptor list;
  passthrough : bool;
  levels : level_info list;
  payload : payload_info option;
  output : output;
  out_refusal : string; (* why [--out] is refused where it is not permitted *)
}

let generated ?(role = Framework) ?(required = false) ?(source = Flag) ?file_max name
    description shape =
  {
    role;
    desc =
      {
        name;
        description;
        shape;
        source;
        secret = false;
        env = None;
        file_max;
        required;
        many = false;
        default = None;
      };
  }

let declared d =
  { desc = d; role = Declared }
  ::
  (match d.file_max with
  | None -> []
  | Some n ->
      [
        generated ~source:d.source ~role:(Alternative d.name) (d.name ^ "-file")
          ("Read " ^ d.name ^ " from a file or stdin (-).")
          (File n);
      ])

let flags_for_payload p =
  let form =
    match p.text_input with
    | None -> []
    | Some (key, _, desc) ->
        [
          generated ~role:Payload_field ~source:Payload ~file_max:p.max_bytes key desc
            (String (None, Some p.max_bytes));
          generated ~role:Payload_field ~source:Payload (key ^ "-file")
            ("Read " ^ key ^ " from a file or stdin (-).")
            (File p.max_bytes);
        ]
  in
  form
  @ [
      generated ~role:Payload_field ~source:Payload ~required:(p.text_input = None) "file"
        "Read structured payload from a file or stdin (-)." (File p.max_bytes);
    ]

let selector_flags levels =
  check (unique (List.map (fun l -> l.level_name) levels)) "Duplicate level.";
  let rec visit previous = function
    | [] -> []
    | l :: tail ->
        let xs = l.selectors in
        List.iter
          (fun other ->
            let contains a b = List.for_all (fun x -> List.mem x b) a in
            if List.exists (fun x -> List.mem x other) xs then
              check (contains xs other <> contains other xs) "Ambiguous selector sets.")
          previous;
        let fresh = List.filter (fun x -> not (List.exists (List.mem x) previous)) xs in
        List.map
          (fun key ->
            generated ~role:Selector key ("Select " ^ l.level_name ^ " detail.") Bool)
          fresh
        @ visit (xs :: previous) tail
  in
  visit [] levels

(* Local delta. What [--out] saves, or why it is refused. [writes] and [twin] are the
   registry's knowledge of the action: every read can export its JSON data, a payload
   write leaves that to its check, and an export or a planned large result is saved as it
   is. Parse.select decides whether a destination is permitted. *)
let destination =
  " Relative paths resolve inside the artifact directory, which is created when needed; \
   absolute paths must stay inside it. The parent directory must exist. An existing file \
   there is replaced."

let twin_out path =
  ( "With --json, save the JSON data to this file instead of printing it. Text output is \
     not saved." ^ destination,
    Printf.sprintf
      "--out on %S saves JSON data: its text output is bounded and printed inline. Add \
       --json."
      path )

let out_flag ~path ~levels ~output ~writes ~twin =
  let eligible =
    List.filter (fun l -> l.artifact) levels
    |> List.map (fun l -> String.concat " " (List.map (( ^ ) "--") l.selectors))
    |> String.concat " or "
  in
  let check =
    match twin with
    | Some twin -> Printf.sprintf " Its check %S saves its JSON data with --json." twin
    | None -> ""
  in
  let description =
    match (output, twin) with
    | Binary, _ -> "Save the exported bytes to this file." ^ check
    | Artifact, _ ->
        "Save the result to this file instead of printing it: its text rendering, or its \
         JSON data with --json." ^ check
    | Bounded, Some twin ->
        Printf.sprintf
          "Only the check %S accepts --out, with --json: it saves the check's JSON data \
           to this file."
          twin
    | Bounded, None ->
        "With --json, save the JSON data to this file instead of printing it. "
        ^
        if eligible = "" then "Text output is not saved."
        else "Text is saved only with " ^ eligible ^ "."
  in
  let refusal =
    if writes then
      Printf.sprintf
        "--out is not accepted by %S: a write prints its receipt so its outcome is never \
         only in a file."
        path
      ^ Option.fold ~none:""
          ~some:(Printf.sprintf " Its check %S accepts --json --out <path>.")
          twin
    else
      Printf.sprintf
        "--out on %S saves JSON data: its text output is bounded and printed inline. Add \
         --json%s."
        path
        (if eligible = "" then ""
         else ", or select " ^ eligible ^ " to save that level's text")
  in
  (description ^ destination, refusal)

let model ~(globals : 'g t) ~(local : 'i t) ~path ~levels ~payload ~output ~writes ~twin =
  check
    ((not globals.passthrough) && List.for_all (fun d -> d.source = Flag) globals.fields)
    "Globals must be flags.";
  let args, flags = List.partition (fun d -> d.source = Argument) local.fields in
  check (unique (List.map (fun d -> d.name) args)) "Duplicate argument.";
  let rec order optional = function
    | [] -> ()
    | d :: tail ->
        check
          ((not (optional && d.required)) && ((not d.many) || tail = []))
          "Invalid positional order.";
        order (not d.required) tail
  in
  order false args;
  let out_description, out_refusal = out_flag ~path ~levels ~output ~writes ~twin in
  let out =
    if output <> Bounded || (not writes) || payload <> None then
      [ generated "out" out_description Destination ]
    else []
  in
  let flags =
    List.concat_map (fun d -> declared { d with source = Global }) globals.fields
    @ List.concat_map declared flags
    @ selector_flags levels
    @ Option.fold ~none:[] ~some:flags_for_payload payload
    @ List.map (fun k -> generated k (k ^ " output.") Bool) [ "help"; "json"; "version" ]
    @ out
  in
  check
    (unique (List.map (fun f -> f.desc.name) flags))
    "Duplicate flag or generated flag collision.";
  { args; flags; passthrough = local.passthrough; payload; output; levels; out_refusal }

(* The model of the check that shares its inputs with a payload write. *)
let twin path m =
  let description, out_refusal = twin_out path in
  let flag f =
    if f.desc.name = "out" then { f with desc = { f.desc with description } } else f
  in
  { m with flags = List.map flag m.flags; out_refusal }

let shared f = f.desc.source = Global || (f.role = Framework && f.desc.shape = Bool)
