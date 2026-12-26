open Protocol
open Input

type route = Help of string | Version_info | Exit_codes
type 'a target = Hub | Leaf of 'a * model

type 'a routing = {
  name : string;
  shared : flag_spec list;
  lookup : string -> 'a target option;
  children : string -> string list;
}

type raw = {
  positionals : string list;
  flags : (string * string list) list;
  pass : string list;
}

type selection = {
  raw : raw;
  level : string option;
  (* Local delta. The selected level is artifact-eligible. Delivery keeps a
     default selection's excerpt and gives this one a receipt. *)
  artifact_level : bool;
  out : string option;
  values : (descriptor * string list) list;
  files : (descriptor * int * string) list;
}

type 'a resolution = Offline of route | Run of 'a * selection | Invalid of issue

exception Invalid_input of issue

let reject ?path msg =
  let diagnostic =
    match bounded msg "" with
    | "" ->
        issue usage.code
          "Usage details omitted; use --help to inspect accepted commands and inputs."
    | detail -> issue ?path "invalid_value" detail
  in
  raise (Invalid_input diagnostic)

let flag_values flags key = Option.value ~default:[] (List.assoc_opt key flags)
let first flags k = match flag_values flags k with [] -> None | x :: _ -> Some x

let is_option s =
  String.starts_with ~prefix:"-" s && s <> "-" && not (matches "-[0-9]+" s)

let distance a b =
  let row = Array.init (String.length b + 1) Fun.id in
  String.iteri
    (fun i x ->
      let prev = ref row.(0) in
      row.(0) <- i + 1;
      String.iteri
        (fun j y ->
          let old = row.(j + 1) in
          row.(j + 1) <- min (!prev + if x = y then 0 else 1) (1 + min old row.(j));
          prev := old)
        b)
    a;
  row.(String.length b)

let suggest unknown names =
  if String.length unknown > 128 then ""
  else
    let words s =
      String.split_on_char '-' s
      |> List.filter (fun w -> w <> "file" && String.length w > 2)
    in
    let mine = words unknown in
    let ranked =
      List.filter_map
        (fun k ->
          let shared = List.length (List.filter (fun w -> List.mem w mine) (words k)) in
          let d = distance unknown k in
          if shared > 0 || (String.length unknown >= 4 && d <= 2) then Some (-shared, d, k)
          else None)
        names
      |> List.sort compare
    in
    let rec take n = function
      | [] -> []
      | _ when n = 0 -> []
      | (_, _, k) :: xs -> ("--" ^ k) :: take (n - 1) xs
    in
    if ranked = [] then "" else " Similar: " ^ String.concat ", " (take 3 ranked) ^ "."

(* Local delta. A rejected word as one quoted line of at most 32 characters, which a
   diagnostic always has room for. *)
let echo word =
  let b = Buffer.create 64 in
  let rec add i count =
    if i < String.length word then (
      if count = 32 then Buffer.add_string b "\u{2026}"
      else
        let d = String.get_utf_8_uchar word i in
        let n = Uchar.utf_decode_length d in
        (match Uchar.to_int (Uchar.utf_decode_uchar d) with
        | 0x22 | 0x5c -> Printf.bprintf b "\\%c" word.[i]
        | u when u < 0x20 || (u >= 0x7f && u < 0xa0) || u = 0x2028 || u = 0x2029 ->
            Printf.bprintf b "\\u%04x" u
        | _ -> Buffer.add_substring b word i n);
        add (i + n) (count + 1))
  in
  add 0 0;
  "\"" ^ Buffer.contents b ^ "\""

let split_flags args =
  let rec loop formats = function
    | [] | "--" :: _ -> List.rev formats
    | "--json" :: xs | "--json=true" :: xs -> loop (Some Json :: formats) xs
    | "--json=false" :: xs -> loop (Some Text :: formats) xs
    | x :: xs when String.starts_with ~prefix:"--json=" x -> loop (None :: formats) xs
    | _ :: xs -> loop formats xs
  in
  match loop [] args with
  | [ Some f ] -> (f, Some f)
  | Some Json :: _ -> (Json, None)
  | _ -> (Text, None)

let source_key = function Argument -> "args" | Global -> "globals" | _ -> "flags"

let label d =
  if d.source = Argument then "argument <" ^ d.name ^ ">" else "flag --" ^ d.name

let field_path d =
  if d.source = Payload && d.name = "file" then [ Key "file" ]
  else [ Key (source_key d.source); Key d.name ]

let check_value d s =
  if not (accepts d.shape s) then
    reject
      ~path:[ Key (source_key d.source); Key d.name ]
      (bounded
         ("Invalid " ^ label d ^ "; expected " ^ expected d.shape ^ ".")
         ("Invalid " ^ label d ^ "; see --help for accepted values."))

(* Local delta. [json_export] permits an explicit destination for data the
   caller will deliver as JSON, whatever level is selected. *)
let select ?(json_export = false) (m : model) raw =
  let chosen = ref [] and values = ref [] and files = ref [] in
  (* Report malformed flags in caller order. Keep declaration order for
     required inputs and for the file origins seen by the handler. *)
  List.iter
    (fun (name, xs) ->
      let f = List.find (fun f -> f.desc.name = name) m.flags in
      List.iter (check_value f.desc) xs;
      if f.role = Selector then (
        if xs <> [ "true" ] then reject "Detail selectors must be selected, not negated.";
        chosen := name :: !chosen))
    raw.flags;
  let add d xs =
    if d.source = Argument then List.iter (check_value d) xs;
    let alternative =
      Option.bind d.file_max (fun _ -> first raw.flags (d.name ^ "-file"))
    in
    if xs <> [] && alternative <> None then reject "Inline and file inputs are exclusive.";
    (if d.required && xs = [] && alternative = None && d.env = None then
       let field =
         if d.source = Payload then "payload file --file"
         else label d ^ if d.file_max = None then "" else " (or --" ^ d.name ^ "-file)"
       in
       reject ~path:(field_path d) ("Missing required " ^ field ^ "."));
    match (d.shape, xs, alternative, d.file_max) with
    | File n, [ p ], _, _ | _, [], Some p, Some n -> files := (d, n, p) :: !files
    | _ -> values := (d, xs) :: !values
  in
  let rec args (ds : descriptor list) xs =
    match (ds, xs) with
    | [], [] -> ()
    | [], _ -> reject "Unexpected positional argument."
    | d :: rest, [] ->
        add d [];
        args rest []
    | [ d ], _ when d.many -> add d xs
    | d :: rest, x :: tail ->
        add d [ x ];
        args rest tail
  in
  args m.args raw.positionals;
  List.iter
    (fun f ->
      let d = f.desc in
      let xs = flag_values raw.flags d.name in
      match f.role with
      | Declared -> add d xs
      | Payload_field when d.file_max <> None ->
          let limit = Option.get d.file_max in
          List.iter
            (fun s ->
              if String.length s > limit then
                reject ~path:(field_path d)
                  (Printf.sprintf "Flag --%s exceeds the %d-byte limit." d.name limit))
            xs;
          values := (d, xs) :: !values
      | Payload_field -> add d xs
      | _ -> ())
    m.flags;
  (match m.payload with
  | Some { text_input = Some (k, _, _); _ } ->
      let has k = List.mem_assoc k raw.flags in
      if has k && has (k ^ "-file") then
        reject ~path:[ Key "file" ]
          ("Supply only one of --" ^ k ^ " and --" ^ k ^ "-file.");
      if not (has "file" || has k || has (k ^ "-file")) then
        reject ~path:[ Key "file" ]
          ("Supply --file, --" ^ k ^ " or --" ^ k
         ^ "-file; --file may accompany either text form.")
  | _ -> ());
  let level =
    match !chosen with
    | [] -> None
    | xs -> (
        match
          List.find_opt
            (fun l -> List.sort compare l.selectors = List.sort compare xs)
            m.levels
        with
        | None -> reject "Ambiguous or incomplete detail selector set."
        | Some l -> Some l)
  in
  let out = first raw.flags "out" in
  let artifact_level = Option.fold ~none:false ~some:(fun l -> l.artifact) level in
  if out <> None && m.output = Bounded && (not artifact_level) && not json_export then
    reject ~path:[ Key "out" ]
      (bounded m.out_refusal "--out needs --json here. See --help.");
  if List.length (List.filter (fun (_, _, p) -> p = "-") !files) > 1 then
    reject "Multiple stdin consumers are forbidden.";
  {
    raw;
    level = Option.map (fun l -> l.level_name) level;
    artifact_level;
    out;
    values = List.rev !values;
    files = List.rev !files;
  }

(* Local delta. The argument scan reads only these facts about an accepted flag. *)
module Fact = struct
  type t = { name : string; boolean : bool; repeatable : bool }
end

let fact (f : flag_spec) =
  {
    Fact.name = f.desc.name;
    boolean = (match f.desc.shape with Bool -> true | _ -> false);
    repeatable = f.desc.many;
  }

(* A group accepts the grammar's common flags. An endpoint carries its leaf,
   every flag it accepts and whether [--] starts passthrough. *)
type 'l place = Branch | Endpoint of 'l * Fact.t list * bool

type 'l grammar = {
  program : string;
  common : Fact.t list;
  find : string -> 'l place option;
  below : string -> string list;
}

type 'l walk = Answer of route * format * raw | Choice of string * 'l * raw

(* Scan argv through the framework booleans and the offline decision. Raises
   [Invalid_input] with the ordinary diagnostic. A choice selects a leaf only.
   Its inputs are still unchecked. *)
let walk g tokens =
  let rec scan path place options offline pos flags = function
    | [] -> (path, place, offline, List.rev pos, flags, [])
    | token :: tail -> (
        if String.contains token '\000' || not (String.is_valid_utf_8 token) then
          reject "Invalid argv token.";
        let allowed = match place with Branch -> g.common | Endpoint (_, fs, _) -> fs in
        if options && token = "--" then
          match place with
          | Endpoint (_, _, true) ->
              if
                List.exists
                  (fun s -> String.contains s '\000' || not (String.is_valid_utf_8 s))
                  tail
              then reject "Invalid passthrough.";
              (path, place, offline, List.rev pos, flags, tail)
          | _ -> scan path place false offline pos flags tail
        else if options && String.starts_with ~prefix:"--" token then (
          let key, v =
            match String.index_opt token '=' with
            | Some i ->
                ( String.sub token 2 (i - 2),
                  Some (String.sub token (i + 1) (String.length token - i - 1)) )
            | None -> (String.sub token 2 (String.length token - 2), None)
          in
          let f =
            match List.find_opt (fun f -> f.Fact.name = key) allowed with
            | Some f -> f
            | None ->
                let help =
                  String.concat " "
                    (List.filter (( <> ) "") [ g.program; path; "--help" ])
                in
                reject
                  ("Flag --" ^ key ^ " is not accepted here."
                  ^ (match place with
                    | Branch ->
                        " Put command-specific flags after the complete command path."
                    | _ -> "")
                  ^ suggest key (List.map (fun f -> f.Fact.name) allowed)
                  ^ " Use " ^ help ^ ".")
          in
          let x, tail =
            match (v, tail) with
            | Some x, _ -> (x, tail)
            | None, _ when f.Fact.boolean -> ("true", tail)
            | None, x :: rest when not (is_option x) -> (x, rest)
            | _ -> reject "Missing flag value; use equals for a leading dash."
          in
          let old = flag_values flags key in
          if old <> [] && not f.Fact.repeatable then reject "Duplicate flag.";
          scan path place options offline pos
            ((key, x :: old) :: List.remove_assoc key flags)
            tail)
        else if options && is_option token then reject "Unknown option token."
        else if offline <> None then reject "Unexpected token after offline route."
        else
          match place with
          | Endpoint _ -> scan path place options offline (token :: pos) flags tail
          | Branch when path = "" && (token = "version" || token = "exit-codes") ->
              scan path place options
                (Some (if token = "version" then Version_info else Exit_codes))
                pos flags tail
          | Branch -> (
              let next = if path = "" then token else path ^ " " ^ token in
              match if valid_name token then g.find next else None with
              | Some node -> scan next node options offline pos flags tail
              | None ->
                  let unknown =
                    "Unknown command path " ^ echo token ^ ". Use " ^ g.program
                    ^ (if path = "" then "" else " " ^ path)
                    ^ " --help."
                  in
                  let commands = String.concat ", " (g.below path) in
                  reject (bounded (unknown ^ " Commands: " ^ commands ^ ".") unknown)))
  in
  let path, place, offline, positionals, flags, pass =
    scan "" Branch true None [] [] tokens
  in
  let flags = List.rev_map (fun (k, xs) -> (k, List.rev xs)) flags in
  let flag k =
    match first flags k with
    | None | Some "false" -> false
    | Some "true" -> true
    | _ ->
        reject ~path:[ Key "flags"; Key k ]
          ("Invalid flag --" ^ k ^ "; expected true or false.")
  in
  let help = flag "help" and version = flag "version" in
  let format = if flag "json" then Json else Text in
  if (help && (version || offline <> None)) || (version && offline = Some Exit_codes) then
    reject "Conflicting offline routes.";
  let raw = { positionals; flags; pass } in
  if help || tokens = [] then Answer (Help path, format, raw)
  else if version then Answer (Version_info, format, raw)
  else
    match (offline, place) with
    | Some r, _ -> Answer (r, format, raw)
    | _, Branch -> reject "A group requires a command or --help."
    | _, Endpoint (leaf, _, _) -> Choice (path, leaf, raw)

(* Local delta. [json_export] decides for the selected node whether selection
   may export JSON data. It defaults to false. An offline answer saves nothing, so it
   refuses a destination. *)
let resolve ?(json_export = fun _ -> false) router tokens =
  let find p =
    Option.map
      (function
        | Hub -> Branch
        | Leaf (node, m) -> Endpoint ((node, m), List.map fact m.flags, m.passthrough))
      (router.lookup p)
  in
  let g =
    {
      program = router.name;
      common = List.map fact router.shared;
      find;
      below = router.children;
    }
  in
  try
    match walk g tokens with
    | Answer (r, _, raw) ->
        if List.mem_assoc "out" raw.flags then
          reject ~path:[ Key "out" ]
            ("--out is not accepted with "
            ^ (match r with
              | Help _ -> "--help"
              | Version_info -> "--version"
              | Exit_codes -> "exit-codes")
            ^ ": it prints offline text, not a result to save.");
        Offline r
    | Choice (_, (node, m), raw) ->
        Run (node, select ~json_export:(json_export node) m raw)
  with Invalid_input i -> Invalid i

let reference (m : model) ~writes ~path raw =
  let flags =
    List.map
      (fun (k, xs) ->
        let f = List.find (fun f -> f.desc.name = k) m.flags in
        check
          ((not f.desc.secret) && not (List.mem k [ "json"; "version"; "help" ]))
          "Secrets and offline flags cannot appear in invocations.";
        List.iter token xs;
        let vs = List.map (scalar f.desc.shape) xs in
        (k, if f.desc.many then `List vs else List.hd vs))
      raw.flags
  in
  List.iter token (raw.positionals @ raw.pass);
  check
    ((not m.passthrough) || not (List.exists is_option raw.positionals))
    "Ambiguous leading dash.";
  {
    path;
    writes;
    args = raw.positionals;
    flags;
    passthrough = (if m.passthrough then Some raw.pass else None);
  }
