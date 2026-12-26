open Protocol
open Input
open Command
open Registry

let value = function
  | String (a, b) ->
      ("string", opt "minLength" (fun n -> `Int n) a @ opt "maxLength" (fun n -> `Int n) b)
  | Integer (a, b) ->
      ("integer", opt "min" (fun n -> `Int n) a @ opt "max" (fun n -> `Int n) b)
  | Bool -> ("boolean", [])
  | File n -> ("file", [ ("maxBytes", `Int n) ])
  | Url -> ("url", [])
  | Id domain -> ("id", [ ("domain", str domain) ])
  | Pattern (p, d, _) -> ("pattern", [ ("pattern", str p); ("description", str d) ])
  | Destination -> ("output-path", [])
  | Enum xs -> ("enum", [ ("values", strings xs) ])

let value_json kind =
  let k, attrs = value kind in
  obj (("kind", str k) :: attrs)

let description = function
  | File n -> Printf.sprintf "file or stdin (-), max %d bytes" n
  | Destination -> "output destination"
  | Enum xs -> "enum; choices: " ^ String.concat ", " xs
  | Pattern (p, d, _) -> "pattern " ^ p ^ ": " ^ d
  | String (a, b) ->
      "string" ^ suffix "; minimum length " a ^ suffix "; maximum length " b
  | Integer (a, b) -> "integer" ^ suffix "; minimum " a ^ suffix "; maximum " b
  | Id d -> d ^ " ID"
  | x -> fst (value x)

let placeholder = function
  | Bool -> ""
  | File _ | Destination -> "<path>"
  | k -> "<" ^ fst (value k) ^ ">"

let default d = opt "default" (scalar d.shape) d.default

let default_text d =
  match default d with [] -> "" | (_, v) :: _ -> "; default: " ^ compact v

let flag_source f =
  match f.role with
  | Framework -> "framework"
  | Payload_field -> "payload"
  | Selector -> "selector"
  | Alternative _ -> "file"
  | Declared -> if f.desc.source = Global then "global" else "domain"

let flag_name (d : descriptor) =
  "--" ^ d.name ^ if d.shape = Bool then "" else " " ^ placeholder d.shape

let flag_desc (cli : _ cli) d =
  match (d.shape, cli.policy) with
  | Destination, Some p ->
      d.description ^ " Artifact directory: " ^ compact (str p.directory) ^ "."
  | _ -> d.description

let flag_json cli f =
  let d = f.desc in
  obj
    ([
       ("name", str d.name);
       ("description", str (flag_desc cli d));
       ("kind", str (if d.shape = Bool then "boolean" else "value"));
       ("source", str (flag_source f));
       ("required", `Bool d.required);
       ("repeatable", `Bool d.many);
       ("value", value_json d.shape);
     ]
    @ opt "fileAlternative"
        (fun n -> obj [ ("name", str (d.name ^ "-file")); ("maxBytes", `Int n) ])
        d.file_max
    @ opt "credentialEnv" str d.env
    @ (if d.shape = Bool then [] else [ ("valuePlaceholder", str (placeholder d.shape)) ])
    @ (match d.shape with Enum xs -> [ ("choices", strings xs) ] | _ -> [])
    @ default d)

let flag_text cli f =
  let d = f.desc in
  flag_name d ^ " — " ^ flag_desc cli d ^ " [" ^ flag_source f ^ "; "
  ^ description d.shape
  ^ (match d.file_max with
    | None -> ""
    | Some n ->
        Printf.sprintf "; alternative: --%s-file, max %d bytes, exclusive with --%s"
          d.name n d.name)
  ^ (match d.env with None -> "" | Some env -> "; credential fallback: env " ^ env)
  ^ (if d.required then "; required" else "")
  ^ (if d.many then "; repeatable" else "")
  ^ default_text d ^ "]"

let arg_json (d : descriptor) =
  obj
    ([
       ("name", str d.name);
       ("description", str d.description);
       ("required", `Bool d.required);
       ("variadic", `Bool d.many);
       ("value", value_json d.shape);
     ]
    @ default d)

let arg_name (d : descriptor) = d.name ^ if d.many then "..." else ""

let arg_text (d : descriptor) =
  arg_name d ^ " — " ^ d.description ^ " ("
  ^ (if d.required then "required" else "optional")
  ^ "; " ^ description d.shape ^ default_text d ^ ")"

let output_name = function
  | Bounded -> "bounded"
  | Artifact -> "artifact-eligible"
  | Binary -> "binary"

let steps_json steps =
  `List
    (List.map
       (fun (path, description) ->
         obj [ ("path", str path); ("description", str description) ])
       steps)

let section_json = function
  | Paragraphs (title, xs) ->
      obj [ ("kind", str "paragraphs"); ("title", str title); ("paragraphs", strings xs) ]
  | Bullets (title, xs) ->
      obj [ ("kind", str "list"); ("title", str title); ("items", strings xs) ]

(* Reproduce the supplied example as named inputs, replacing each supplied secret
   before projecting it in either format. *)
let example_template (model : model) (s : Parse.selection) =
  let field d xs =
    let value =
      if d.secret then str ("<" ^ d.name ^ ">")
      else if d.many then `List (List.map (scalar d.shape) xs)
      else scalar d.shape (List.hd xs)
    in
    (d.name, value)
  in
  let rec args ds values =
    match (ds, values) with
    | [ d ], _ :: _ when d.many -> [ field d values ]
    | d :: rest, x :: xs -> field d [ x ] :: args rest xs
    | _ -> []
  in
  let flags =
    List.filter_map
      (fun (k, xs) ->
        let f = List.find (fun f -> f.desc.name = k) model.flags in
        match f.role with
        | Framework | Selector -> None
        | Payload_field when k = "file" -> None
        | _ -> Some (field f.desc xs))
      s.raw.flags
  in
  let group k = function [] -> [] | xs -> [ (k, obj xs) ] in
  obj
    (group "args" (args model.args s.raw.positionals)
    @ group "flags" flags
    @ opt "file" str (Parse.first s.raw.flags "file")
    @ opt "level" str s.level @ opt "out" str s.out
    @ if s.raw.pass = [] then [] else [ ("passthrough", strings s.raw.pass) ])

let examples cli n e =
  let (Command c) = e.command in
  List.map
    (fun (args, why) ->
      let selection =
        match Parse.resolve cli.routing (path_tokens c.doc.path @ args) with
        | Run (_, s) when e.validation ->
            (* A check never takes its write's export destination. *)
            let flags = List.filter (fun (k, _) -> k <> "out") s.raw.flags in
            { s with raw = { s.raw with flags }; out = None }
        | Run (_, selection) -> selection
        | _ -> raise (Contract_error "Invalid command example.")
      in
      let fields, display =
        try
          let r =
            Parse.reference e.model ~writes:e.writes ~path:n.doc.path selection.raw
          in
          ([ ("invocation", invocation_json r) ], render_invocation ~executable:cli.name r)
        with Contract_error _ ->
          let template = example_template e.model selection in
          ( [ ("template", template) ],
            "Template (supply actual inputs): " ^ Ecma.envelope template )
      in
      (obj (fields @ [ ("why", str why) ]), display ^ " — " ^ why))
    c.examples
  |> List.split

let payload_help cli twin (p : payload_info) =
  let schema = Option.map (read_invocation cli) p.schema in
  let fields =
    [ ("maxBytes", `Int p.max_bytes) ]
    @ opt "validatePath" str twin
    @ [
        ( "examples",
          `List
            (List.map (fun (v, w) -> obj [ ("payload", v); ("why", str w) ]) p.examples)
        );
      ]
    @ opt "textInput"
        (fun (k, f, d) ->
          obj [ ("flag", str k); ("field", str f); ("description", str d) ])
        p.text_input
    @ opt "schema" invocation_json schema
  in
  let rows =
    [ Printf.sprintf "Structured file or stdin (-), maximum %d bytes." p.max_bytes ]
    @ (match p.text_input with
      | None -> []
      | Some (k, f, _) ->
          [
            Printf.sprintf
              "Supply --file, or one of --%s and --%s-file, or --file with one of them. \
               Text is preserved literally as field %s; maximum %d UTF-8 bytes before \
               JSON wrapping. With --file, the file's JSON object must not carry that \
               field, and the two together stay within the payload limit."
              k k
              (compact (str f))
              p.max_bytes;
          ])
    @ List.map (fun (v, w) -> "Example: " ^ Ecma.envelope v ^ " — " ^ w) p.examples
    @
    match schema with
    | None -> []
    | Some r -> [ "Schema: " ^ render_invocation ~executable:cli.name r ]
  in
  (obj fields, rows)

(* One projection produces both forms. Filtering for reference generation
   affects navigation only, never the registered commands or related links. *)
let project ?documented cli path =
  let n = node cli.nodes path in
  let cli =
    match n.entry with
    | Some { command = Command c; _ } when Option.is_some c.context.artifacts ->
        { cli with policy = None }
    | _ -> cli
  in
  let d = n.doc in
  let children =
    children cli.nodes path
    |> List.filter (fun child ->
        Option.fold ~none:true ~some:(List.mem child.doc.path) documented)
  in
  let model = Option.map (fun e -> e.model) n.entry in
  let args, flags =
    match model with None -> ([], cli.routing.shared) | Some m -> (m.args, m.flags)
  in
  let required =
    List.filter_map
      (fun f ->
        let d = f.desc in
        if not d.required then None
        else
          let key = flag_name d in
          Some
            (match (d.env, d.file_max) with
            | Some k, _ -> "(" ^ key ^ " | env " ^ k ^ ")"
            | _, Some _ -> "(" ^ key ^ " | --" ^ d.name ^ "-file <path>)"
            | _ -> key))
      flags
  in
  let syntax =
    match model with
    | None -> [ "<command> [options]" ]
    | Some m ->
        (match m.payload with
          | Some { text_input = Some (k, _, _); _ } ->
              [
                Printf.sprintf
                  "(--file <path> [--%s <string> | --%s-file <path>] | --%s <string> | \
                   --%s-file <path>)"
                  k k k k;
              ]
          | _ -> [])
        @ [ "[options]" ]
        @ if m.passthrough then [ "[-- <tokens...>]" ] else []
  in
  let usage =
    String.concat " "
      (List.filter (( <> ) "")
         ([ cli.name; path ]
         @ List.map
             (fun a ->
               if a.required then "<" ^ arg_name a ^ ">" else "[" ^ arg_name a ^ "]")
             args
         @ required @ syntax))
  in
  let lines = Buffer.create 512 in
  let add s = Buffer.add_string lines (s ^ "\n") in
  let section title = function
    | [] -> ()
    | xs ->
        add "";
        add (title ^ ":");
        List.iter add xs
  in
  add d.summary;
  if d.description <> "" && d.description <> d.summary then add d.description;
  add "";
  add ("Usage: " ^ usage);
  let edge_list = ref d.related in
  let link (p, why) =
    if p <> path && not (List.mem_assoc p !edge_list) then
      edge_list := !edge_list @ [ (p, why) ]
  in
  let kind, fields, flows, examples, example_lines, extra =
    match n.entry with
    | None -> ((if path = "" then "root" else "group"), [], [], [], [], fun () -> ())
    | Some e ->
        let (Command c) = e.command in
        let output = e.model.output in
        let flows = List.filter (fun f -> List.mem_assoc c.doc.path f.steps) cli.flows in
        List.iter (fun f -> List.iter link f.steps) flows;
        Option.iter
          (fun t -> link (t, "Validate this payload before applying it."))
          e.twin;
        if e.validation then link (c.doc.path, "Apply this payload.");
        let effects = if e.writes then "write" else "read"
        and presentation = if e.presentation = Query then "query" else "outcome" in
        section "Effects" [ effects ];
        section "Presentation" [ presentation ];
        let examples, text = examples cli n e in
        let levels =
          List.map
            (fun l ->
              ( l.level_name,
                obj
                  [
                    ("selectors", strings l.selectors);
                    ("output", str (if l.artifact then "artifact-eligible" else "bounded"));
                  ] ))
            e.model.levels
        in
        let _, _, _, _, twin = properties c.action in
        let payload = Option.map (payload_help cli twin) e.model.payload in
        let fields =
          [
            ("effects", str effects);
            ("presentation", str presentation);
            ("levels", obj levels);
          ]
          @ opt "payload" fst payload
          @ if output = Bounded then [] else [ ("output", str (output_name output)) ]
        in
        ( (if e.validation then "validation" else "command"),
          fields,
          flows,
          examples,
          text,
          fun () ->
            section "Levels"
              (List.map
                 (fun l ->
                   l.level_name ^ ": "
                   ^ String.concat " " (List.map (( ^ ) "--") l.selectors)
                   ^ " ("
                   ^ (if l.artifact then "artifact-eligible" else "bounded")
                   ^ ")")
                 e.model.levels);
            Option.iter (fun (_, xs) -> section "Payload" xs) payload;
            if output <> Bounded then section "Output" [ output_name output ] )
  in
  section "Commands"
    (List.map (fun n -> cli.name ^ " " ^ n.doc.path ^ " — " ^ n.doc.summary) children);
  section "Arguments" (List.map arg_text args);
  if path <> "" then (
    add "";
    add ("Global flags: " ^ cli.name ^ " --help"));
  section "Flags"
    (List.filter_map
       (fun f -> if path <> "" && shared f then None else Some (flag_text cli f))
       flags);
  extra ();
  section "Examples" example_lines;
  List.iter
    (function
      | Paragraphs (t, xs) -> section t xs
      | Bullets (t, xs) -> section t (List.map (( ^ ) "- ") xs))
    d.sections;
  section "Related"
    (List.map (fun (p, why) -> cli.name ^ " " ^ p ^ " --help — " ^ why) !edge_list);
  section "Skills" (List.map (fun (p, why) -> p ^ " — " ^ why) d.skills);
  section "Flows"
    (List.map
       (fun f ->
         f.id ^ ": "
         ^ String.concat " → " (List.map (fun (p, d) -> p ^ " (" ^ d ^ ")") f.steps))
       flows);
  let data =
    obj
      ([
         ("path", str path);
         ("kind", str kind);
         ("summary", str d.summary);
         ("description", str d.description);
         ("usage", strings [ usage ]);
         ( "children",
           `List
             (List.map
                (fun n ->
                  obj [ ("path", str n.doc.path); ("summary", str n.doc.summary) ])
                children) );
         ("related", steps_json !edge_list);
         ("flags", `List (List.map (flag_json cli) flags));
         ("arguments", `List (List.map arg_json args));
         ( "skills",
           `List
             (List.map
                (fun (p, d) -> obj [ ("path", str p); ("readWhen", str d) ])
                d.skills) );
         ("sections", `List (List.map section_json d.sections));
         ("dynamicHelp", `Bool d.dynamic);
         ( "flows",
           `List
             (List.map
                (fun f -> obj [ ("id", str f.id); ("steps", steps_json f.steps) ])
                flows) );
       ]
      @ fields
      @ [ ("examples", `List examples) ])
  in
  (data, Buffer.contents lines)

let help_node cli p = fst (project cli p)

let exit_codes cli =
  let exits =
    [
      (0, "success", "The command completed successfully.");
      (1, "failed", "The operation failed.");
      (2, "usage", "Correct local arguments or input before retrying.");
      ( 3,
        "connection",
        "Diagnose connection or context acquisition with the registered doctor." );
      (4, "version", "Resolve version incompatibility before retrying.");
    ]
  in
  let data =
    obj
      [
        ( "exits",
          `List
            (List.map
               (fun (n, k, d) ->
                 obj [ ("code", `Int n); ("exitClass", str k); ("description", str d) ])
               exits) );
        ( "errors",
          obj
            (List.map
               (fun k ->
                 ( k.code,
                   obj
                     [
                       ("exitClass", str (exit_class k.classification));
                       ("description", str k.description);
                       ("exitCode", `Int (exit_code k.classification));
                     ] ))
               cli.catalog) );
      ]
  in
  let lines =
    List.map (fun (n, k, d) -> Printf.sprintf "%d: %s — %s" n k d) exits
    @ [ "" ]
    @ List.map
        (fun k ->
          Printf.sprintf "%s: exit %d (%s) — %s" k.code (exit_code k.classification)
            (exit_class k.classification) k.description)
        cli.catalog
  in
  (data, String.concat "\n" lines ^ "\n")

let enrich host env cancel path h ((value, body) as static) =
  let duration = float h.deadline_ms /. 1000. in
  let expires = Host.now host +. duration
  and deadline = Unix.gettimeofday () +. duration in
  let stop = Atomic.make false in
  let cancelled () =
    Atomic.get stop || cancel ()
    || Host.now host >= expires
    || Unix.gettimeofday () >= deadline
  in
  let result = Atomic.make None in
  let work () =
    let blocks = try h.provide ~path ~env ~cancelled with _ -> [] in
    Atomic.set result (Some blocks)
  in
  let rec wait () =
    if cancelled () then []
    else
      match Atomic.get result with
      | Some blocks -> blocks
      | None ->
          Thread.delay 0.001;
          wait ()
  in
  try
    if cancelled () then static
    else (
      ignore (Thread.create work ());
      let blocks = Fun.protect ~finally:(fun () -> Atomic.set stop true) wait in
      if blocks = [] || List.length blocks > h.max_blocks then static
      else
        let context =
          `List
            (List.map
               (fun msg ->
                 text msg;
                 obj [ ("text", str msg) ])
               blocks)
        in
        let appendix = "\nContext:\n" ^ String.concat "\n\n" blocks ^ "\n" in
        if
          size (obj [ ("context", context) ]) > h.max_bytes
          || String.length appendix > h.max_bytes
        then static
        else (obj (Wire.fields value @ [ ("context", context) ]), body ^ appendix))
  with _ -> static

let offline cli host env cancel = function
  | Parse.Version_info ->
      ( obj [ ("name", str cli.name); ("version", str cli.version) ],
        cli.name ^ " " ^ cli.version )
  | Exit_codes -> exit_codes cli
  | Help path -> (
      let static = project cli path in
      match cli.help with
      | Some h when (node cli.nodes path).doc.dynamic ->
          enrich host env cancel path h static
      | _ -> static)
