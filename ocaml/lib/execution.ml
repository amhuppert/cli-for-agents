open Protocol
open Command
open Registry

(* Local sources are resolved together, before the lazy decoder or app.
   Only the verified origin, never the content, can enter a replay. *)
let label (d : Input.descriptor) =
  let key =
    match d.source with
    | Argument -> "Argument <" ^ d.name ^ ">"
    | Payload -> "Payload --" ^ d.name
    | Flag | Global ->
        (if d.source = Global then "Global" else "Flag")
        ^ " --" ^ d.name
        ^ if d.file_max = None then "" else "-file"
  in
  if d.secret then "Secret " ^ key else key

(* Local delta. The cause names only these errnos. The Unix host's synthetic EINVAL for a
   non-regular file and every other failure keep the generic cause. *)
let read_cause exn =
  let generic code =
    "file read failed" ^ code ^ "; check that it is a readable regular file."
  in
  match exn with
  | Unix.Unix_error (Unix.ENOENT, _, _) -> "file does not exist."
  | Unix.Unix_error (Unix.EISDIR, _, _) -> "path is a directory, not a file."
  | Unix.Unix_error (Unix.ENOTDIR, _, _) -> "a parent path component is not a directory."
  | Unix.Unix_error ((Unix.EACCES | Unix.EPERM), _, _) -> "OS denied read access."
  | Unix.Unix_error (Unix.ENAMETOOLONG, _, _) -> generic " (ENAMETOOLONG)"
  | Unix.Unix_error (Unix.ELOOP, _, _) -> generic " (ELOOP)"
  | Unix.Unix_error (Unix.ENXIO, _, _) -> generic " (ENXIO)"
  | _ -> generic ""

let file_text host cancel ((d : Input.descriptor), n, path) =
  Host.check_cancelled cancel;
  let fail msg cause =
    let label = label d in
    let why =
      if d.secret then label ^ " " ^ cause
      else if path = "-" then label ^ " stdin " ^ cause
      else
        Path_reason.reason
          (fun q -> label ^ " " ^ q path ^ " " ^ cause)
          ~bare:(label ^ " " ^ cause)
          ~overflow:(label ^ " " ^ cause ^ " Its path exceeds the diagnostic limit.")
    in
    fail_input ~why:(bounded why msg) msg
  in
  let overflow () =
    fail "Input file exceeds its byte limit."
      (Printf.sprintf "exceeds the %d-byte limit." n)
  in
  let s =
    try host.Host.read_file ~cancelled:cancel ~max_bytes:n path with
    | Host.Too_large -> overflow ()
    | Host.Cancelled -> raise Host.Cancelled
    | exn -> fail "Input file could not be read." ("could not be read: " ^ read_cause exn)
  in
  Host.check_cancelled cancel;
  if String.length s > n then overflow ();
  if not (String.is_valid_utf_8 s) then
    fail "Input is not valid UTF-8." "is not valid UTF-8 text.";
  (* Local delta. A string file alternative keeps literal text, including NUL,
     subject only to its declared UTF-16 length. *)
  (match (d.file_max, d.shape) with
  | Some _, Input.String (lo, hi) when not (Input.within lo hi (Input.length s)) ->
      fail "Input file value is invalid."
        (Printf.sprintf "expected %s, measured length %d." (Input.expected d.shape)
           (Input.length s))
  | _ -> ());
  s

let materialize (s : Parse.selection) host env cancel secrets =
  let values =
    List.map
      (fun ((d : Input.descriptor), xs) ->
        let xs =
          match (xs, d.env) with
          | [], Some k -> (
              match env k with
              | None when not d.required -> []
              | Some x when Input.accepts d.shape x -> [ x ]
              | _ -> fail_input ("Missing or invalid credential for --" ^ d.name ^ "."))
          | _ -> xs
        in
        if d.secret then secrets := xs @ !secrets;
        Option.iter
          (fun n ->
            if List.exists (fun x -> String.length x > n) xs then
              raise (Refused (diagnostic input)))
          d.file_max;
        ((d.source, d.name), xs))
      s.values
  in
  let files =
    List.map
      (fun ((d, _, path) as f) ->
        let x = file_text host cancel f in
        if d.secret then secrets := path :: x :: !secrets;
        ( ((d.source, d.name), [ x ]),
          if d.secret then None else Some { source = d.source; name = d.name; path } ))
      s.files
  in
  let all = List.map fst files @ values in
  let get src key = Option.value ~default:[] (List.assoc_opt (src, key) all) in
  (get, List.filter_map snd files)

let payload_data (p : Input.payload_info) get origins =
  let field key = match get Payload key with [] -> None | x :: _ -> Some x in
  let raw = field "file" in
  let origin =
    List.find_opt (fun (o : origin) -> o.source = Payload && o.name = "file") origins
  in
  let fail message cause =
    let bare = "Payload --file " ^ cause in
    let why =
      match origin with
      | None -> bare
      | Some { path = "-"; _ } -> "Payload --file stdin " ^ cause
      | Some o ->
          Path_reason.reason
            (fun q -> "Payload --file " ^ q o.path ^ " " ^ cause)
            ~bare
            ~overflow:(bare ^ " Its path exceeds the diagnostic limit.")
    in
    if bounded why "" = "" then raise (Refused (diagnostic input));
    fail_input ~why message
  in
  let parsed =
    Option.map
      (fun s ->
        try parse_json s
        with Contract_error reason -> fail "Input is not valid JSON." reason)
      raw
  in
  let extra =
    Option.bind p.text_input (fun (k, key, _) ->
        let flag = if field k = None then k ^ "-file" else k in
        Option.map (fun x -> ("--" ^ flag, (key, str x))) (field flag))
  in
  match (parsed, raw, extra) with
  | Some v, Some s, None -> (v, s, false)
  | None, None, Some (_, pair) ->
      let v = obj [ pair ] in
      (v, Ecma.envelope v, false)
  | Some (`Assoc xs), _, Some (flag, ((key, _) as pair)) ->
      if List.mem_assoc key xs then
        fail "Payload names its text field twice."
          (Printf.sprintf "already holds field %s, which %s supplies; give it once."
             (Path_reason.quote key) flag);
      let v = payload_object (xs @ [ pair ]) in
      let bytes = Ecma.envelope v in
      if String.length bytes > p.max_bytes then
        fail "Payload exceeds its byte limit."
          (Printf.sprintf "and %s together exceed the %d-byte limit." flag p.max_bytes);
      (v, bytes, true)
  | Some _, _, Some (flag, (key, _)) ->
      fail "Payload file cannot take a text input."
        (Printf.sprintf
           "must hold a JSON object to be combined with %s: the text becomes its field \
            %s."
           flag (Path_reason.quote key))
  | _ -> fail_input "Missing payload."

let thrown secrets exn =
  let name, msg =
    match exn with
    | Failure s -> ("Failure", s)
    | Invalid_argument s -> ("Invalid_argument", s)
    | Contract_error s -> ("ContractError", s)
    | Sys_error s -> ("Sys_error", s)
    | Unix.Unix_error (e, _, _) -> ("Unix_error", Unix.error_message e)
    | _ -> (Printexc.exn_slot_name exn, Printexc.to_string exn)
  in
  let normalize s = Str.global_replace (Str.regexp "[ \n\r\t]+") " " s in
  let secrets =
    List.concat_map
      (fun s -> [ s; String.trim s; normalize (String.trim s); String.escaped s ])
      secrets
    |> List.filter (( <> ) "")
    |> List.sort_uniq (fun x y ->
        let c = compare (String.length y) (String.length x) in
        if c = 0 then compare x y else c)
  in
  let redact s =
    List.fold_left
      (fun s secret -> Str.global_replace (Str.regexp_string secret) "<redacted>" s)
      s secrets
  in
  let s = redact (normalize (redact msg)) in
  let rec cut i =
    if i = 0 then None
    else
      let v = String.sub s 0 i in
      if bounded v "" = "" then cut (i - 1) else Some v
  in
  let message = cut (min Limits.summary (String.length s)) in
  obj
    [
      ( "thrown",
        obj
          ([ ("name", str (bounded (redact name) "Exception")) ]
          @ opt "message" str message) );
    ]

let decode p (value, bytes, combined) =
  let f = Lazy.force p.decode in
  let result = try f value with _ -> fail_input "Payload decoder failed." in
  match result with
  | Ok x -> (x, bytes)
  | Error [] ->
      raise (Contract_error "A refusing decoder must supply at least one issue.")
  | Error issues ->
      let why = if combined then p.combined_why else None in
      raise (Refused (diagnostic ?why ~issues input))

let reader selected readers =
  Lazy.force
    (match selected with
    | None -> readers.base
    | Some k -> (List.find (fun l -> l.info.level_name = k) readers.levels).run)

(* Erase the heterogeneous payload and prepared types only in a closure
   over the exact decoder and commit function chosen for this leaf. *)
let bind ~command_path ~validation ~selected ~operation action request args get =
  (* A write becomes uncertain at dispatch. Record the handler's acknowledgement
     before inspecting response data or invoking any other application code. *)
  let dispatch payload_hash run =
    operation := Unacknowledged { command_path; payload_hash };
    match run () with
    | Applied (r, result) ->
        operation := Acknowledged r;
        result
    | Not_applied e ->
        operation := Unapplied;
        Error e
    | Unknown (r, e) ->
        operation := Uncertain r;
        Error e
  in
  match action with
  | Read r ->
      let f = reader selected r in
      fun app -> f request app args
  | Write lazy_f ->
      let f = Lazy.force lazy_f in
      fun app -> dispatch None (fun () -> f request app args)
  | Payload_read (p, r) ->
      let value, _ = decode p (payload_data p.info get request.input_files) in
      let f = reader selected r in
      fun app -> f request app args value
  | Mutation m -> (
      let value, bytes =
        decode m.payload (payload_data m.payload.info get request.input_files)
      in
      let digest = hash bytes and prepare = Lazy.force m.prepare in
      let commit = if validation then None else Some (Lazy.force m.commit) in
      fun app ->
        match prepare request app args value with
        | Error refusal -> Error refusal
        | Ok p -> (
            match commit with
            | None ->
                let checked =
                  Ecma.encode
                    (obj
                       ([ ("valid", `Bool true); ("payloadHash", str digest) ]
                       @ opt "preview" Fun.id p.preview))
                in
                ok ?guidance:p.meta.authored
                  ~outcome:(Option.value ~default:(outcome "valid") p.meta.outcome)
                  (match p.shown with
                  | Some text -> ecma ~text checked
                  | None -> structural checked)
            | Some run ->
                Host.check_cancelled request.cancelled;
                dispatch (Some digest) (fun () ->
                    run request app args ~hash:digest p.value)))

type completed = {
  report : report;
  batch : Guidance.batch option;
  policy : (policy option, string) result;
  failures : (error_kind * string) list;
  presentation : presentation;
  offline : bool;
}

let skipped ?(command_path = "") ?(validation = false) ?(operation = Read_only)
    ?(presentation = Query) ?(offline = false) (cli : _ cli) result =
  {
    report = { command_path; validation; operation; result };
    batch = None;
    policy = Ok cli.policy;
    failures = [];
    presentation;
    offline;
  }

let check_reply cli model result =
  let data =
    match result with
    | Ok (s : success) ->
        check (s.binary = None || model.Input.output = Binary) "Undeclared binary output.";
        Some s.data
    | Error r ->
        check (List.mem r.error.kind cli.catalog) "Unregistered error.";
        r.extra
  in
  (* Local delta. Checked data were validated by their constructor. *)
  Option.iter (fun d -> if Option.is_none d.ecma then check_json d.body) data;
  result

let execute (cli : _ cli) host env cancel emit e (s : Parse.selection) =
  let (Command c) = e.command in
  let command_path = c.doc.path and validation = e.validation in
  let observe typ = emit (obj [ ("type", str typ); ("commandPath", str command_path) ]) in
  let operation = ref (if e.writes then Unapplied else Read_only) in
  let secrets = ref [] in
  let caught default exn =
    if cancel () then diagnostic cancelled
    else
      match exn with
      | Host.Cancelled -> diagnostic cancelled
      | Refused err -> err
      | _ ->
          let kind = match exn with Contract_error _ -> contract | _ -> default in
          let details = try Some (thrown !secrets exn) with _ -> None in
          diagnostic ?details kind
  in
  let phase = ref contract in
  try
    Host.check_cancelled cancel;
    let get, origins = materialize s host env cancel secrets in
    let globals = cli.globals.project { get = (fun _ -> get Global); pass = [] } in
    let args = c.input.project { get; pass = s.raw.pass } in
    let request =
      {
        globals;
        env;
        host;
        cancelled = cancel;
        input_files = origins;
        read = read_invocation cli;
        write = write_invocation cli;
      }
    in
    observe "handler.load";
    let run =
      bind ~command_path ~validation ~selected:s.level ~operation c.action request args
        get
    in
    Host.check_cancelled cancel;
    phase := acquisition;
    if c.context.has_context then observe "context.acquire";
    let app =
      match c.context.acquire request with
      | Ok v -> v
      | Error err ->
          check (List.mem err.kind cli.catalog) "Unregistered context error.";
          raise (Refused err)
    in
    let failures = ref [] in
    let record (k : error_kind) = failures := (k, k.description) :: !failures in
    let report, batch, policy =
      Fun.protect
        ~finally:(fun () ->
          Option.iter
            (fun f ->
              observe "context.release";
              try f app with _ -> record release)
            c.context.release)
        (fun () ->
          let result =
            try
              Host.check_cancelled cancel;
              check_reply cli e.model (run app)
            with exn -> Error (refuse (caught handler exn))
          in
          let report = { command_path; validation; operation = !operation; result } in
          let batch =
            try
              let b = Option.map (fun f -> f request app report) c.context.guidance in
              Option.iter (fun b -> List.iter emit (Guidance.firings b)) b;
              b
            with _ ->
              record (if cancel () then cancelled else guidance);
              None
          in
          let policy =
            match c.context.artifacts with
            | None -> Ok cli.policy
            | Some resolve -> (
                try Ok (Some (resolve request app report))
                with _ -> Error "Artifact policy could not be collected.")
          in
          (report, batch, policy))
    in
    {
      report;
      batch;
      policy;
      failures = List.rev !failures;
      presentation = e.presentation;
      offline = false;
    }
  with exn ->
    skipped ~command_path ~validation ~operation:!operation ~presentation:e.presentation
      cli
      (Error (refuse (caught !phase exn)))
