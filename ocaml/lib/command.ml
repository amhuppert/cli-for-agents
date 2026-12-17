open Protocol
open Input

type data = { body : json; render : (unit -> string) option }

let data ?text encode value =
  { body = encode value; render = Option.map (fun f () -> f value) text }

let json value = data Fun.id value

type binary = { basename : string; mime : string; bytes : string }
type meta = { authored : Guidance.t option; outcome : outcome option }
type success = { data : data; binary : binary option; meta : meta; issues : issue list }
type refusal = { error : error; meta : meta; extra : data option }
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
  { error; meta = { authored = guidance; outcome }; extra = data }

type commit =
  | Applied of recovery * reply
  | Not_applied of refusal
  | Unknown of recovery * refusal

type 'a prepared = { value : 'a; preview : json option; meta : meta }

let prepared ?preview ?guidance ?outcome value =
  Option.iter check_json preview;
  { value; preview; meta = { authored = guidance; outcome } }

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
}

let payload ?schema ?text_input ~max_bytes ~examples decode =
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
  { info = { schema; text_input; max_bytes; examples }; decode }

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
}

type 'g command = Command : ('g, 'app, 'i) leaf -> 'g command

let command ?(output = Bounded) ~context ~input ~examples doc action =
  check (examples <> []) "A command needs at least one example.";
  List.iter (fun (_, why) -> text why) examples;
  Command { doc; context; input; examples; output; action }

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
