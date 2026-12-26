open Protocol
open Input

(* Local delta. [ecma] holds the checked value and bytes behind [body].
   Only [ecma] and [structural] set it and skip the ordinary reply check. *)
type data = { body : json; render : (unit -> string) option; ecma : Ecma.t option }

let data ?text encode value =
  { body = encode value; render = Option.map (fun f () -> f value) text; ecma = None }

let json value = data Fun.id value
let ecma ~text t = { body = Ecma.value t; render = Some (fun () -> text); ecma = Some t }

(* Local delta. The deferred text is the two-space
   [JSON.stringify] of the same checked value. *)
let structural t =
  { body = Ecma.value t; render = Some (fun () -> Ecma.indented t); ecma = Some t }

type binary = { basename : string; mime : string; bytes : string }
type meta = { authored : Guidance.t option; outcome : outcome option }
type success = { data : data; binary : binary option; meta : meta; issues : issue list }

(* Local delta. [paired] selects the details-first error layout. Only
   [paired_refusal] sets it. *)
type refusal = { error : error; meta : meta; extra : data option; paired : bool }
type reply = (success, refusal) result

module Reply = struct
  let data = function
    | Ok (s : success) -> Some s.data.body
    | Error r -> Option.map (fun d -> d.body) r.extra

  let outcome = function
    | Ok (s : success) -> s.meta.outcome
    | Error (r : refusal) -> r.meta.outcome

  let error = function Ok _ -> None | Error r -> Some r.error
  let issues = function Ok (s : success) -> s.issues | Error r -> r.error.issues

  let guided = function
    | Ok (s : success) -> Option.is_some s.meta.authored
    | Error (r : refusal) -> Option.is_some r.meta.authored
end

let ok ?guidance ?outcome ?(issues = []) data =
  Ok { data; binary = None; meta = { authored = guidance; outcome }; issues }

let binary ?guidance ?outcome ?(issues = []) ~basename ~media_type:mime ~summary bytes =
  media_type mime;
  text basename;
  check
    (String.length basename <= 128
    && basename <> "." && basename <> ".."
    && not (String.exists (function '/' | '\\' -> true | _ -> false) basename))
    "Invalid artifact basename.";
  Ok
    {
      data = summary;
      meta = { authored = guidance; outcome };
      issues;
      binary = Some { basename; mime; bytes };
    }

let refuse ?guidance ?outcome ?data error =
  { error; meta = { authored = guidance; outcome }; extra = data; paired = false }

let paired_refusal error = { (refuse error) with paired = true }

type commit =
  | Applied of recovery * reply
  | Not_applied of refusal
  | Unknown of recovery * refusal

type 'a prepared = {
  value : 'a;
  preview : json option;
  shown : string option;
  meta : meta;
}

let prepared ?preview ?text:shown ?guidance ?outcome value =
  Option.iter check_json preview;
  { value; preview; shown; meta = { authored = guidance; outcome } }

type 'g request = {
  globals : 'g;
  env : string -> string option;
  host : Host.t;
  cancelled : unit -> bool;
  input_files : origin list;
  read : string list -> read invocation;
  write : string list -> write invocation;
}

type report = {
  command_path : string;
  validation : bool;
  operation : operation;
  result : reply;
}

type ('g, 'app) context = {
  has_context : bool;
  acquire : 'g request -> ('app, error) result;
  release : ('app -> unit) option;
  guidance : ('g request -> 'app -> report -> Guidance.batch) option;
  artifacts : ('g request -> 'app -> report -> policy) option;
}

let context ?release ?guidance ?artifacts acquire =
  { has_context = true; acquire; release; guidance; artifacts }

let none =
  {
    has_context = false;
    acquire = (fun _ -> Ok ());
    release = None;
    guidance = None;
    artifacts = None;
  }

type section = Paragraphs of string * string list | Bullets of string * string list

type doc = {
  path : string;
  summary : string;
  description : string;
  related : (string * string) list;
  skills : (string * string) list;
  sections : section list;
  dynamic : bool;
}

let doc ?(description = "") ?(related = []) ?(skills = []) ?(sections = [])
    ?(dynamic = false) path summary =
  command_path path;
  text summary;
  if description <> "" then text description;
  List.iter
    (fun (p, d) ->
      command_path p;
      text d)
    related;
  List.iter
    (fun (p, d) ->
      text p;
      text d;
      check
        (Filename.is_relative p
        && (not (String.contains p '\\' || String.contains p ':'))
        && not
             (List.exists
                (fun x -> List.mem x [ ".."; "."; "" ])
                (String.split_on_char '/' p)))
        "Invalid skill path.")
    skills;
  List.iter
    (function
      | Paragraphs (t, xs) | Bullets (t, xs) ->
          text t;
          check (xs <> []) "Empty section.";
          List.iter text xs)
    sections;
  { path; summary; description; related; skills; sections; dynamic }

type flow = { id : string; steps : (string * string) list }
type output = Input.output = Bounded | Artifact | Binary
type presentation = Query | Outcome

type 'a payload = {
  info : payload_info;
  decode : (json -> ('a, issue list) result) Lazy.t;
  combined_why : string option;
}

let payload ?schema ?text_input ?combined_why ~max_bytes ~examples decode =
  Option.iter Protocol.summary combined_why;
  natural max_bytes;
  check (examples <> []) "Missing payload examples.";
  let values =
    List.map
      (fun (p, why) ->
        text why;
        check_json p;
        limit max_bytes p;
        obj [ ("payload", p); ("why", str why) ])
      examples
  in
  limit Limits.payload_examples (`List values);
  Option.iter
    (fun (k, field, d) ->
      name k;
      check (not (List.mem k reserved)) "Reserved text flag.";
      text field;
      text d)
    text_input;
  { info = { schema; text_input; max_bytes; examples }; decode; combined_why }

type 'a level = { info : level_info; run : 'a Lazy.t }

let level ?selectors ?(artifact = false) level_name run =
  name level_name;
  let selectors = Option.value ~default:[ level_name ] selectors in
  check (selectors <> [] && unique selectors) "Empty or duplicate selectors.";
  List.iter
    (fun k ->
      name k;
      check (not (List.mem k reserved)) "Reserved selector.")
    selectors;
  { info = { level_name; selectors; artifact }; run }

type ('g, 'app, 'i) handler = 'g request -> 'app -> 'i -> reply

type 'a readers = {
  base : 'a Lazy.t;
  levels : 'a level list;
  presentation : presentation;
}

type ('g, 'a, 'i) action =
  | Read of ('g, 'a, 'i) handler readers
  | Write of ('g request -> 'a -> 'i -> commit) Lazy.t
  | Payload_read :
      'p payload * ('g request -> 'a -> 'i -> 'p -> reply) readers
      -> ('g, 'a, 'i) action
  | Mutation : {
      check_path : string;
      payload : 'p payload;
      prepare : ('g request -> 'a -> 'i -> 'p -> ('v prepared, refusal) result) Lazy.t;
      commit : ('g request -> 'a -> 'i -> hash:string -> 'v -> commit) Lazy.t;
    }
      -> ('g, 'a, 'i) action

let read ?(presentation = Query) ?(levels = []) base = Read { base; levels; presentation }
let write f = Write f

let payload_read ?(presentation = Query) ?(levels = []) p base =
  Payload_read (p, { base; levels; presentation })

let mutation ~check payload ~prepare ~commit =
  command_path check;
  Mutation { check_path = check; payload; prepare; commit }

let reader_info r = List.map (fun l -> l.info) r.levels

let properties = function
  | Read r -> (false, r.presentation, reader_info r, None, None)
  | Write _ -> (true, Outcome, [], None, None)
  | Payload_read (p, r) -> (false, r.presentation, reader_info r, Some p.info, None)
  | Mutation m -> (true, Outcome, [], Some m.payload.info, Some m.check_path)

type ('g, 'app, 'i) leaf = {
  doc : doc;
  output : output;
  input : 'i Input.t;
  context : ('g, 'app) context;
  examples : (string list * string) list;
  action : ('g, 'app, 'i) action;
  failure_detail : int option;
  max_bytes : int option;
}

type 'g command = Command : ('g, 'app, 'i) leaf -> 'g command

(* Local delta. [failure_detail] is the most bytes of detail that a failure prints. [max_bytes]
   replaces the output budget of the CLI. *)
let command ?(output = Bounded) ?failure_detail ?max_bytes ~context ~input ~examples doc
    action =
  check (examples <> []) "A command needs at least one example.";
  List.iter (fun (_, why) -> text why) examples;
  Option.iter natural failure_detail;
  Option.iter
    (fun n -> check (safe_int n && n >= Limits.minimum_output) "Invalid output budget.")
    max_bytes;
  Command { doc; context; input; examples; output; action; failure_detail; max_bytes }

type help_context = {
  deadline_ms : int;
  max_blocks : int;
  max_bytes : int;
  provide :
    path:string ->
    env:(string -> string option) ->
    cancelled:(unit -> bool) ->
    string list;
}

let help_context ?(deadline_ms = 500) ?(max_blocks = 3) ~max_bytes provide =
  natural deadline_ms;
  natural max_bytes;
  check (max_blocks > 0 && max_blocks <= 3) "Invalid block count.";
  { deadline_ms; max_blocks; max_bytes; provide }
