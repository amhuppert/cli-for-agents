open Protocol

type fixture = {
  host : Host.t;
  calls : string list ref;
  files : (string, string) Hashtbl.t;
  clock : float ref;
}

let host f = f.host
let calls f = List.rev !(f.calls)
let files f = Hashtbl.to_seq f.files |> List.of_seq |> List.sort compare
let advance f seconds = f.clock := !(f.clock) +. seconds

let fixture ?(files = []) ?(directories = []) ?(stdin = "") () =
  let calls = ref []
  and clock = ref 0.
  and contents = Hashtbl.create 16
  and dirs = Hashtbl.create 16 in
  let log kind path = calls := (kind ^ " " ^ path) :: !calls in
  (* Initial paths and reads keep their earlier spelling. *)
  let resolve = Host.resolve ~cwd:"/" ~link:(fun _ -> None) in
  let kind p =
    let p = Host.trim p in
    if Hashtbl.mem dirs p then Host.Directory
    else if Hashtbl.mem contents p then File
    else Missing
  in
  let rec mkdir p =
    let p = Host.trim p in
    if kind p = Host.File then raise (Unix.Unix_error (Unix.ENOTDIR, "mkdir", p))
    else if kind p <> Directory then (
      if p <> "/" then mkdir (Filename.dirname p);
      Hashtbl.replace dirs p ())
  in
  mkdir "/";
  List.iter (fun p -> mkdir (resolve p)) directories;
  List.iter
    (fun (p, v) ->
      let p = resolve p in
      mkdir (Filename.dirname p);
      check (kind p = Missing) "Duplicate fixture.";
      Hashtbl.add contents p v)
    files;
  (* Local delta. The host walks the fixture's actual entries like the Unix
     host, without links or disk access. *)
  let canonical p =
    if p = "" then raise (Unix.Unix_error (Unix.ENOENT, "realpath", p));
    Host.walk ~cwd:"/" ~real:Fun.id
      ~lookup:(fun p ->
        match kind p with Host.Directory -> Host.Dir | File -> Nondir | _ -> Absent)
      p
  in
  let read_file ~cancelled ~max_bytes path =
    Host.check_cancelled cancelled;
    log "read" path;
    let s =
      if path = "-" then stdin
      else
        let p = resolve path in
        match Hashtbl.find_opt contents p with
        | Some s -> s
        | None ->
            raise
              (Unix.Unix_error
                 ((if kind p = Directory then Unix.EISDIR else Unix.ENOENT), "read", p))
    in
    if String.length s > max_bytes then raise Host.Too_large;
    s
  in
  let publish ~replace p content =
    log "write" p;
    let parent = Filename.dirname p in
    if String.ends_with ~suffix:"/" p then
      raise (Unix.Unix_error (Unix.EISDIR, "open", p));
    (match kind parent with
    | Host.Directory -> ()
    | Missing -> raise (Unix.Unix_error (Unix.ENOENT, "stat", parent))
    | _ -> raise (Unix.Unix_error (Unix.ENOTDIR, "stat", parent)));
    match (kind p, Hashtbl.find_opt contents p) with
    | Host.Directory, _ when replace -> raise (Unix.Unix_error (Unix.EISDIR, "rename", p))
    | Directory, _ -> raise Host.Collision
    | _, Some old when (not replace) && old <> content -> raise Host.Collision
    | _ -> Hashtbl.replace contents p content
  in
  let host =
    {
      Host.canonical =
        (fun p ->
          log "canonical" p;
          canonical p);
      kind =
        (fun p ->
          log "kind" p;
          kind p);
      ensure =
        (fun p ->
          log "ensure" p;
          mkdir p);
      read_file;
      publish;
      now = (fun () -> !clock);
      sleep =
        (fun ~cancelled seconds -> if not (cancelled ()) then clock := !clock +. seconds);
    }
  in
  { host; calls; files = contents; clock }

type observation = { output : run_result; events : json list }

let run ?host ?(env = fun _ -> None) ?cancelled ~format cli args =
  let host = match host with Some h -> h | None -> (fixture ()).host in
  let events = ref [] in
  let output =
    Runtime.invoke ~format ~host ~env ?cancelled
      ~emit:(fun v -> events := v :: !events)
      cli args
  in
  { output; events = List.rev !events }

let expect_bounded ?(max_bytes = Limits.default_output) result =
  check (Response.measured result <= max_bytes) "Response exceeded its output budget."

let events typ o =
  List.filter (fun event -> Wire.word (Wire.fields event) "type" = typ) o.events

let expect_lazy o =
  check
    (events "handler.load" o = [] && events "context.acquire" o = [])
    "Unexpected handler load or context acquisition."

type exception_fields = { reason : string; extra : string list; remove_when : string }

type disclosure = {
  command : string;
  text : run_result;
  json : run_result;
  text_fields : string list;
  json_fields : string list;
  exception_fields : exception_fields option;
}

let expect_disclosure_parity ?(satisfied = []) (cli : _ Registry.cli) observations =
  let max_bytes = cli.max_bytes in
  check
    (unique (List.map (fun o -> o.command) observations))
    "Duplicate disclosure observation.";
  let failures = ref [] in
  let diff x y = List.filter (fun k -> not (List.mem k y)) x |> List.sort compare in
  let describe cmd label = function
    | [] -> ()
    | xs -> failures := (cmd ^ " " ^ label ^ " " ^ compact (strings xs)) :: !failures
  in
  List.iter
    (fun o ->
      check
        (Option.is_some (Registry.node cli.nodes o.command).entry)
        ("Expected a command: " ^ o.command);
      expect_bounded ~max_bytes o.json;
      expect_bounded ~max_bytes o.text;
      let extra =
        match o.exception_fields with
        | None -> []
        | Some e ->
            text e.reason;
            text e.remove_when;
            check
              (not (List.mem e.remove_when satisfied))
              ("Expired disclosure exception for " ^ o.command);
            check (e.extra <> []) "Empty disclosure exception.";
            e.extra
      in
      List.iter
        (fun xs ->
          check (unique xs) "Duplicate disclosure field.";
          List.iter text xs)
        [ extra; o.text_fields; o.json_fields ];
      let only = diff o.json_fields o.text_fields in
      describe o.command "text-only" (diff o.text_fields o.json_fields);
      describe o.command "unlisted JSON-only" (diff only extra);
      describe o.command "stale exception" (diff extra only))
    observations;
  check (!failures = []) (String.concat "\n" (List.sort compare !failures))

type pair = { as_text : observation; as_json : observation }

type spill = {
  inline : observation;
  spilled : observation;
  budget : int;
  expected : string;
  saved : string;
}

type default_run = { path : string; default : pair }
type default_level = { runs : default_run list; unverified : string list }

type fixtures = {
  offline_paths : unit -> observation list;
  schema_issues : unit -> pair * issue list;
  conflict : unit -> pair;
  page : unit -> observation * read invocation * int;
  shell : unit -> observation * string * read invocation;
  unicode : unit -> spill;
  recovery : unit -> pair * operation * string;
  default_level : unit -> default_level;
}

let contract_tests (cli : _ Registry.cli) fixtures =
  let bound o = expect_bounded ~max_bytes:cli.max_bytes o.output in
  let both f pair =
    f pair.as_text;
    f pair.as_json
  in
  let get v key = Wire.get (Wire.fields v) key in
  let field o = get o.output.envelope in
  let contains s sub =
    try
      ignore (Str.search_forward (Str.regexp_string sub) s 0);
      true
    with Not_found -> false
  in
  let offline () =
    let runs = fixtures.offline_paths () in
    check (runs <> []) "Missing offline observations.";
    List.iter
      (fun o ->
        bound o;
        expect_lazy o;
        check (List.mem o.output.exit_code [ 0; 2 ]) "Unexpected offline exit.")
      runs
  in
  let schema () =
    let pair, expected = fixtures.schema_issues () in
    both
      (fun o ->
        bound o;
        check
          (events "context.acquire" o = [] && o.output.exit_code = 2)
          "Schema refusal acquired context or lost usage classification.")
      pair;
    let error = field pair.as_json "error" in
    check (get error "code" = str input.code && expected <> []) "Missing input failure.";
    List.iter
      (fun i ->
        check
          (List.mem (issue_json i) (Wire.list (get error "issues"))
          && contains pair.as_text.output.stderr i.detail)
          "Schema issue lost.")
      expected
  in
  let conflict () =
    let pair = fixtures.conflict () in
    both
      (fun o ->
        bound o;
        check
          (List.length (events "guidance.arbitrate" o) = 1
          && events "guidance.rule_fired" o <> []
          && o.output.exit_code = 1)
          "Unexpected arbitration or classification.";
        match events "guidance.conflict" o with
        | [ e ] ->
            check
              (List.length (Wire.list (get (get e "conflict") "instructions")) = 2)
              "Lost conflict owners."
        | _ -> raise (Contract_error "Expected one guidance conflict."))
      pair;
    let instruction = Wire.string (field pair.as_json "instruction") in
    check
      (get (field pair.as_json "error") "code" = str guidance.code
      && String.starts_with ~prefix:"Stop and report" instruction
      && contains pair.as_text.output.stderr instruction)
      "Lost conflict guidance."
  in
  let page () =
    let o, ref_, n = fixtures.page () in
    bound o;
    let body = get (field o "payload") "data" in
    let omission = get body "omission" in
    check
      (get omission "total" = obj [ ("kind", str "unknown") ]
      && get omission "truncated" = `Bool true
      && get omission "returned" = `Int n
      && List.length (Wire.list (get body "items")) = n
      && get omission "reveal" = invocation_json ref_)
      "Unknown total or reveal lost."
  in
  let shell () =
    let o, executable, r = fixtures.shell () in
    bound o;
    let rendered = render_invocation ~executable r in
    check
      (o.output.exit_code = 0 && contains (Wire.string (field o "hint")) rendered)
      "Hint lost its shell-safe invocation."
  in
  let unicode () =
    let s = fixtures.unicode () in
    bound s.inline;
    bound s.spilled;
    let payload = field s.spilled "payload" in
    let manifest = get payload "artifact" and spill = get payload "spill" in
    check
      (Response.measured s.inline.output = s.budget
      && get (field s.inline "payload") "kind" = str "inline"
      && Response.measured s.spilled.output <= s.budget
      && Input.length s.expected <= s.budget
      && String.length s.expected > s.budget
      && s.saved = s.expected
      && s.spilled.output.exit_code = 0
      && get manifest "bytes" = `Int (String.length s.saved)
      && get manifest "sha256" = str (hash s.saved)
      && get manifest "reason" = str "stdout_budget_exceeded"
      && get spill "maxBytes" = `Int s.budget
      && get spill "inlineBytes" = `Int (String.length s.saved))
      "Unicode spill failed."
  in
  let recovery () =
    let pair, operation, instruction = fixtures.recovery () in
    both bound pair;
    let o = pair.as_json in
    check
      (o.output.exit_code = 1
      && pair.as_text.output.exit_code = 1
      && get (field o "error") "code" = str output.code
      && field o "effect" = str (effect_name operation)
      && Some (field o "recovery") = recovery_of operation
      && field o "instruction" = str instruction
      && contains pair.as_text.output.stderr instruction
      && contains pair.as_text.output.stderr (effect_name operation))
      "Lost recovery after delivery failure."
  in
  let default_level () =
    let { runs; unverified } = fixtures.default_level () in
    let entries =
      List.filter_map
        (fun (n : _ Registry.node) -> Option.map (fun e -> (n.doc.path, e)) n.entry)
        cli.nodes
    in
    (* Query defaults with a declared output policy are eligible to publish artifacts. *)
    let queries =
      List.filter_map
        (fun (path, (e : _ Registry.entry)) ->
          let (Command.Command c) = e.command in
          if e.presentation = Command.Query && c.output = Command.Bounded then Some path
          else None)
        entries
      |> List.sort compare
    in
    let quoted s = compact (str s) in
    let covered = List.map (fun r -> r.path) runs in
    check (unique covered) "Duplicate worst-case run.";
    List.iter
      (fun { path; default } ->
        let e =
          match List.assoc_opt path entries with
          | Some e -> e
          | None -> raise (Contract_error ("Unknown command " ^ quoted path ^ "."))
        in
        let (Command.Command c) = e.command in
        let max_bytes = Option.value ~default:cli.max_bytes c.max_bytes in
        List.iter
          (fun (format, o) ->
            let label = quoted path ^ " " ^ format ^ " output" in
            let event = Wire.fields in
            let resolved =
              match events "command.resolve" o with e :: _ -> event e | [] -> []
            in
            check
              (resolved = [] || Wire.word resolved "format" = format)
              (label ^ " is not a " ^ format ^ " run.");
            (* Credit only the named leaf at its default selection: no level, no other
               path. The first resolved leaf is the invocation itself. *)
            let selected =
              List.assoc_opt "commandPath" resolved = Some (str path)
              && not (List.mem_assoc "level" resolved)
            and loaded =
              List.exists
                (fun e -> Wire.word (event e) "commandPath" = c.doc.path)
                (events "handler.load" o)
            in
            check (selected && loaded)
              (label ^ " did not run " ^ quoted path ^ " at its default selection.");
            List.iter
              (fun e ->
                let size key = compact (Wire.get (event e) key) in
                raise
                  (Contract_error
                     (label ^ " spilled at its default level: " ^ size "inlineBytes"
                    ^ " bytes exceeds the " ^ size "maxBytes" ^ "-byte budget.")))
              (events "output.spill" o);
            check (o.output.exit_code = 0)
              (Printf.sprintf "%s failed with exit %d; a worst-case run succeeds." label
                 o.output.exit_code);
            check
              (get (get o.output.envelope "payload") "kind" = str "inline")
              (label ^ " wrote an artifact instead of staying inline.");
            expect_bounded ~max_bytes o.output)
          [ ("text", default.as_text); ("json", default.as_json) ])
      runs;
    check (unique unverified) "Duplicate unverified entry.";
    List.iter
      (fun path ->
        check
          (List.mem path queries && not (List.mem path covered))
          ("Stale unverified entry " ^ quoted path ^ "."))
      unverified;
    let missing =
      List.filter (fun p -> not (List.mem p covered || List.mem p unverified)) queries
    in
    check (missing = [])
      ("No worst-case run for query commands "
      ^ compact (strings missing)
      ^ ". Supply one run per query command, or list it under unverified in your own \
         test file.")
  in
  [
    ("offline-paths", offline);
    ("schema-issue-survival", schema);
    ("single-guidance-arbitration", conflict);
    ("unknown-totals", page);
    ("shell-safe-references", shell);
    ("unicode-spill", unicode);
    ("operation-recovery", recovery);
    ("default-level-inline", default_level);
  ]

let contract_fixtures (cli : _ Registry.cli) =
  let open Command in
  let offline_paths () =
    let routes =
      List.map
        (fun (n : _ Registry.node) ->
          (if n.doc.path = "" then [] else Registry.path_tokens n.doc.path) @ [ "--help" ])
        cli.nodes
    in
    List.concat_map
      (fun format ->
        List.map (run ~format cli)
          (routes @ [ [ "version" ]; [ "exit-codes" ]; [ "--!" ] ]))
      [ Text; Json ]
  in
  let budget = Limits.minimum_output and executable = "tool path's" in
  let build ?(context = none) ?(args = []) ?(output = Bounded) action =
    let doctor =
      command ~context:none
        ~input:Input.(optional (flag "query" "Filter." (string ())))
        ~examples:[ ([], "Check.") ]
        (doc "doctor" "Doctor.")
        (read (lazy (fun _ () _ -> ok (json `Null))))
    in
    let inspect =
      command ~context ~output ~input:(Input.pure ())
        ~examples:[ (args, "Inspect.") ]
        (doc "inspect" "Inspect.") action
    in
    Registry.create ~globals:(Input.pure ()) ~doctor:[ "doctor" ] ~name:executable
      ~version:"1"
      ~artifacts:{ directory = "/artifacts"; forbidden_roots = [] }
      ~on_conflict:ignore ~max_bytes:budget [ doctor; inspect ]
  in
  let pair ?host app args =
    {
      as_text = run ?host ~format:Text app args;
      as_json = run ?host ~format:Json app args;
    }
  in
  let schema_issues () =
    let expected =
      [ issue ~path:[ Key "items"; Index 0; Key "name" ] "schema" "Name required." ]
    in
    let p =
      payload ~max_bytes:128
        ~examples:[ (obj [ ("name", str "a") ], "One name.") ]
        (lazy (fun _ -> Error expected))
    in
    let args = [ "--file=-" ] in
    let app =
      build
        ~context:(context (fun _ -> Ok ()))
        ~args
        (payload_read p (lazy (fun _ () () () -> ok (json `Null))))
    in
    (pair ~host:(host (fixture ~stdin:"{}" ())) app ("inspect" :: args), expected)
  in
  let conflict () =
    let rule =
      Guidance.steering ~commands:[ "inspect" ] ~id:"rule" (fun () ->
          Some (Guidance.instruction ~owner:"rule" "Inspect remote state."))
    in
    let context =
      context
        ~guidance:(fun _ () _ ->
          Guidance.evaluate ~command:"inspect" ~on_fire:ignore [ rule ] ())
        (fun _ -> Ok ())
    in
    let app =
      build ~context
        (read
           (lazy
             (fun _ () () ->
               ok
                 ~guidance:(Guidance.instruction ~owner:"handler" "Inspect local state.")
                 (json `Null))))
    in
    pair app [ "inspect" ]
  in
  let once args f =
    let app = build (read (lazy (fun req () () -> f (req.read args)))) in
    (run ~format:Json app [ "inspect" ], Registry.read_invocation app args)
  in
  let page () =
    let o, r = once [ "doctor" ] (fun more -> ok (json (page ~more [ `Int 0 ]))) in
    (o, r, 1)
  in
  let shell () =
    let o, r =
      once [ "doctor"; "--query=a b' $()" ] (fun r ->
          ok ~guidance:(Guidance.hint r "Inspect") (json `Null))
    in
    (o, executable, r)
  in
  let unicode () =
    let content = ref "" and f = fixture () in
    let app = build (read (lazy (fun _ () () -> ok (json (str !content))))) in
    let get () = run ~host:f.host ~format:Json app [ "inspect" ] in
    let left = budget - Response.measured (get ()).output in
    content :=
      String.concat "" (List.init (left / 4) (fun _ -> "😀"))
      ^ String.make (left mod 4) 'x';
    let inline = get () in
    let expected =
      Str.global_replace (Str.regexp_string !content) (!content ^ "😀")
        inline.output.stdout
    in
    content := !content ^ "😀";
    let spilled = get () in
    let saved =
      match files f with
      | [ (_, v) ] -> v
      | _ -> raise (Contract_error "Expected a single spill artifact.")
    in
    { inline; spilled; budget; expected; saved }
  in
  let recovery () =
    let refs = recovery ("receipt", "saved-42") []
    and msg = "Inspect state before another write." in
    let app =
      build ~output:Artifact
        (write
           (lazy
             (fun _ () () ->
               Applied
                 ( refs,
                   ok ~guidance:(Guidance.instruction ~owner:"operation" msg) (json `Null)
                 ))))
    in
    (* An explicit export replaces a file but cannot replace a directory. *)
    let f = fixture ~directories:[ "/artifacts/taken" ] () in
    (pair ~host:f.host app [ "inspect"; "--out=taken" ], Acknowledged refs, msg)
  in
  let default_level () = { runs = []; unverified = [] } in
  { offline_paths; schema_issues; conflict; page; shell; unicode; recovery; default_level }
