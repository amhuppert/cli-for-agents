open Protocol
open Command

type 'g entry = {
  command : 'g command;
  model : Input.model;
  writes : bool;
  validation : bool;
  presentation : presentation;
  twin : string option;
}

type 'g node = { doc : doc; entry : 'g entry option }

type 'g cli = {
  name : string;
  version : string;
  globals : 'g Input.t;
  nodes : 'g node list;
  routing : ('g node * 'g entry) Parse.routing;
  doctor : read invocation;
  catalog : error_kind list;
  flows : flow list;
  documentation : string option;
  help : help_context option;
  policy : policy option;
  max_bytes : int;
  on_conflict : json -> unit;
}

let parent path =
  match String.rindex_opt path ' ' with None -> "" | Some i -> String.sub path 0 i

let children nodes path =
  List.filter (fun n -> n.doc.path <> "" && parent n.doc.path = path) nodes

let node nodes p =
  match List.find_opt (fun n -> n.doc.path = p) nodes with
  | Some n -> n
  | None -> raise (Contract_error ("Unknown path " ^ p))

let path_tokens p = String.split_on_char ' ' p

let invocation routing writes xs =
  match Parse.resolve routing xs with
  | Parse.Run ((n, e), s) ->
      check (writes = e.writes) "Unexpected invocation effect.";
      Parse.reference e.model ~writes ~path:n.doc.path s.raw
  | Invalid i -> raise (Contract_error i.detail)
  | Offline _ -> raise (Contract_error "Expected a command invocation.")

let read_invocation cli = invocation cli.routing false
let write_invocation cli = invocation cli.routing true

let valid cli expected xs =
  try
    match Parse.resolve cli.routing xs with
    | Run ((n, e), s) ->
        invocation_json (Parse.reference e.model ~writes:e.writes ~path:n.doc.path s.raw)
        = expected
    | _ -> false
  with Contract_error _ -> false

let fallback cli entry (s : Parse.selection) =
  let (Command c) = entry.command in
  let model = entry.model in
  if s.raw.pass <> [] || List.exists (fun (_, _, p) -> p = "-") s.files then None
  else
    try
      (* Rebuild in declaration order. Only original tokens can be suggested,
         so resolved credentials and file contents cannot leak into the hint. *)
      let flags =
        List.filter_map
          (fun (f : Input.flag_spec) ->
            let d = f.desc in
            match (f.role, List.assoc_opt d.name s.raw.flags) with
            | Framework, _ | _, None -> None
            | _, Some [ s ] when Some s = d.default -> None
            | _, Some values -> Some (d.name, values))
          model.flags
      in
      let r = Parse.reference model ~writes:true ~path:c.doc.path { s.raw with flags } in
      if valid cli (invocation_json r) (argv r) then
        Some (Guidance.hint r "Apply the validated payload")
      else None
    with Contract_error _ -> None

let create ?(description = "") ?(groups = []) ?(flows = []) ?(errors = []) ?documentation
    ?help_context ?artifacts ?(max_bytes = Limits.default_output) ?on_conflict ~name
    ~version ~globals ~doctor commands =
  text name;
  text version;
  if description <> "" then text description;
  Option.iter text documentation;
  check
    (Option.is_some artifacts
    || List.exists (fun (Command c) -> Option.is_some c.context.artifacts) commands)
    "Provide an artifact policy or a context resolver.";
  check
    (Option.is_some on_conflict
    || List.for_all (fun (Command c) -> Option.is_none c.context.guidance) commands)
    "Guidance requires a conflict sink.";
  let on_conflict = Option.value ~default:ignore on_conflict in
  let catalog = kernel @ errors in
  check (unique (List.map (fun k -> k.code) catalog)) "Duplicate error code.";
  let root =
    {
      doc =
        {
          path = "";
          summary = name;
          description;
          related = [];
          skills = [];
          sections = [];
          dynamic = false;
        };
      entry = None;
    }
  in
  let leaves =
    List.concat_map
      (fun (Command c as command) ->
        let writes, presentation, levels, payload, twin = properties c.action in
        let model =
          Input.model ~globals ~local:c.input ~path:c.doc.path ~levels ~payload
            ~output:c.output ~writes ~twin
        in
        let entry = { command; model; writes; presentation; validation = false; twin } in
        if writes then
          Option.iter (limit Limits.recovery)
            (recovery_of
               (Unacknowledged
                  {
                    command_path = c.doc.path;
                    payload_hash = Option.map (fun _ -> String.make 64 '0') payload;
                  }));
        { doc = c.doc; entry = Some entry }
        ::
        (match twin with
        | None -> []
        | Some path ->
            [
              {
                doc = { c.doc with path; summary = "Validate: " ^ c.doc.summary };
                entry =
                  Some
                    {
                      entry with
                      model = Input.twin path model;
                      validation = true;
                      writes = false;
                      twin = None;
                    };
              };
            ]))
      commands
  in
  let nodes =
    List.sort
      (fun a b -> compare a.doc.path b.doc.path)
      ((root :: List.map (fun doc -> { doc; entry = None }) groups) @ leaves)
  in
  check (unique (List.map (fun n -> n.doc.path) nodes)) "Duplicate command or group path.";
  let lookup p =
    List.find_opt (fun n -> n.doc.path = p) nodes
    |> Option.map (fun n ->
        match n.entry with None -> Parse.Hub | Some e -> Parse.Leaf ((n, e), e.model))
  in
  let shared =
    List.filter Input.shared
      (Input.model ~globals ~local:(Input.pure ()) ~path:"" ~levels:[] ~payload:None
         ~output:Bounded ~writes:true ~twin:None)
        .flags
  in
  let routing =
    {
      Parse.name;
      shared;
      lookup;
      children = (fun path -> List.map (fun n -> n.doc.path) (children nodes path));
    }
  in
  List.iter
    (fun n ->
      check ((node nodes (parent n.doc.path)).entry = None) "Parent must be a group.";
      List.iter (fun (p, _) -> ignore (node nodes p)) n.doc.related;
      check
        (n.doc.skills = [] || documentation <> None)
        "Skill references require a documentation root.";
      match n.entry with
      | None -> ()
      | Some e ->
          let (Command c) = e.command in
          (* A check shares the examples already admitted for its write. *)
          List.iter
            (fun (args, _) ->
              match Parse.resolve routing (path_tokens c.doc.path @ args) with
              | Run ((target, _), _) when target.doc.path = c.doc.path -> ()
              | Invalid i ->
                  raise
                    (Contract_error ("Invalid example for " ^ c.doc.path ^ ": " ^ i.detail))
              | _ -> raise (Contract_error "Example must invoke its command."))
            c.examples;
          Option.iter
            (fun (p : Input.payload_info) ->
              Option.iter (fun args -> ignore (invocation routing false args)) p.schema)
            e.model.payload)
    nodes;
  check (unique (List.map (fun f -> f.id) flows)) "Duplicate flow id.";
  List.iter
    (fun f ->
      identifier f.id;
      check (f.steps <> []) "Empty flow.";
      List.iter
        (fun (p, d) ->
          text d;
          match (node nodes p).entry with
          | Some { validation = false; _ } -> ()
          | _ -> raise (Contract_error "Flow must name a command."))
        f.steps)
    flows;
  let doctor = invocation routing false doctor in
  limit Limits.references (obj [ ("doctor", invocation_json doctor) ]);
  {
    name;
    version;
    globals;
    nodes;
    routing;
    doctor;
    catalog;
    flows;
    documentation;
    help = help_context;
    policy = artifacts;
    max_bytes;
    on_conflict;
  }
