open Protocol
open Command

type payload =
  | Inline of json
  | Saved of { manifest : json; summary : json; spill : json option }

let payload_json = function
  | Inline x -> obj [ ("kind", str "inline"); ("data", x) ]
  | Saved { manifest; summary; spill } ->
      obj
        ([ ("kind", str "artifact"); ("artifact", manifest); ("summary", summary) ]
        @ opt "spill" Fun.id spill)

type response = {
  executable : string;
  doctor : read invocation;
  operation : operation;
  presentation : presentation;
  primary : string;
  payload : payload option;
  binary : binary option;
  error : error option;
  secondary : (error_kind * string) list;
  issues : issue list;
  outcome : outcome option;
  guidance : Guidance.selection;
}

let line s =
  Str.global_replace (Str.regexp_string "\u{2028}") "\\\\u2028" s
  |> Str.global_replace (Str.regexp_string "\u{2029}") "\\\\u2029"

let structural v =
  let rec render pad v =
    let next = pad ^ "  " in
    let group a b rows =
      if rows = [] then a ^ b
      else a ^ "\n" ^ next ^ String.concat (",\n" ^ next) rows ^ "\n" ^ pad ^ b
    in
    match v with
    | `List xs -> group "[" "]" (List.map (render next) xs)
    | `Assoc xs ->
        group "{" "}"
          (xs |> List.map (fun (k, x) -> compact (str k) ^ ": " ^ render next x))
    | v -> compact v
  in
  line (render "" v)

let primary offline d =
  let rendered = match d.render with None -> structural d.body | Some f -> f () in
  let lines = String.split_on_char '\n' rendered in
  let reserved =
    [
      "outcome";
      "hint";
      "reminder";
      "instruction";
      "error";
      "issue";
      "why";
      "doctor";
      "doctor argv";
      "continuation";
      "continuation argv";
      "secondary";
      "effect";
      "recovery";
      "details";
      "notice";
      "artifact";
    ]
  in
  let protect s =
    token s;
    if offline then s
    else (
      check (line s = s) "Invalid line separator.";
      let rec skip i =
        if i = String.length s then i
        else
          let u = String.get_utf_8_uchar s i in
          if space (Uchar.to_int (Uchar.utf_decode_uchar u)) then
            skip (i + Uchar.utf_decode_length u)
          else i
      in
      let i = skip 0 in
      let lower = String.lowercase_ascii (String.sub s i (String.length s - i)) in
      if List.exists (fun key -> String.starts_with ~prefix:(key ^ ":") lower) reserved
      then "| " ^ s
      else s)
  in
  let body = String.concat "\n" (List.map protect lines) in
  let rec trim i =
    if i > 0 && (body.[i - 1] = '\n' || body.[i - 1] = ' ') then trim (i - 1) else i
  in
  String.sub body 0 (trim (String.length body))

let references doctor e =
  (if e.kind.classification = Connection then [ ("doctor", invocation_json doctor) ]
   else [])
  @ opt "continuation" invocation_json e.continuation

let assemble (cli : _ Registry.cli) emit (completed : Execution.completed) fallback =
  let report = completed.report in
  let meta, data, binary, err, issues =
    match report.result with
    | Ok s -> (s.meta, Some s.data, s.binary, None, s.issues)
    | Error r -> (r.meta, r.extra, None, Some r.error, r.error.issues)
  in
  emit (obj [ ("type", str "guidance.arbitrate") ]);
  let selected =
    Guidance.select ~command:report.command_path ~executable:cli.name
      ~valid:(Registry.valid cli)
      ~on_conflict:(fun event ->
        emit event;
        cli.on_conflict event)
      ~authored:meta.authored ~fallback completed.batch
  in
  let failures = ref (selected.failures @ completed.failures) in
  let add k msg = failures := !failures @ [ (k, msg) ] in
  let err =
    Option.map
      (fun e ->
        match e.continuation with
        | Some r
          when (not (Registry.valid cli (invocation_json r) (argv r)))
               || size (obj (references cli.doctor e)) > Limits.references ->
            add contract "Invalid or oversized continuation omitted.";
            { e with continuation = None }
        | _ -> e)
      err
  in
  let primary =
    try Option.fold ~none:"" ~some:(primary completed.offline) data
    with _ ->
      add output "Primary rendering failed.";
      ""
  in
  let error, secondary =
    match (err, !failures) with
    | None, (k, msg) :: tail -> (Some (error k msg), tail)
    | _ -> (err, !failures)
  in
  let error =
    match (error, selected.conflict) with
    | Some e, Some conflict ->
        Some
          {
            e with
            details =
              Some (obj ([ ("conflict", conflict) ] @ opt "domain" Fun.id e.details));
          }
    | _ -> error
  in
  {
    executable = cli.name;
    doctor = cli.doctor;
    operation = report.operation;
    presentation = completed.presentation;
    primary;
    payload = Option.map (fun d -> Inline d.body) data;
    binary;
    error;
    secondary;
    issues = issues @ selected.issues;
    outcome = meta.outcome;
    guidance = selected;
  }

let diagnostics r =
  [
    ("issues", `List (List.map issue_json r.issues));
    ( "secondary",
      `List
        (List.map
           (fun (k, msg) -> obj [ ("code", str k.code); ("message", str msg) ])
           r.secondary) );
  ]
  @ opt "details" Fun.id (Option.bind r.error (fun e -> e.details))

let envelope r =
  let required =
    match r.error with
    | None -> [ ("issues", `List (List.map issue_json r.issues)) ]
    | Some e ->
        [
          ( "error",
            obj
              ([
                 ("code", str e.kind.code);
                 ("exitClass", str (exit_class e.kind.classification));
                 ("message", str e.message);
                 ("why", str e.why);
               ]
              @ diagnostics r @ references r.doctor e) );
        ]
  in
  obj
    ([ ("ok", `Bool (r.error = None)); ("effect", str (effect_name r.operation)) ]
    @ opt "recovery" Fun.id (recovery_of r.operation)
    @ opt "payload" payload_json r.payload
    @ opt "outcome" outcome_json r.outcome
    @ [ ("reminders", strings r.guidance.reminders) ]
    @ opt "hint" str r.guidance.hint
    @ opt "instruction" str r.guidance.instruction
    @ required)

let verdict r =
  let head =
    match r.error with
    | None -> [ "success" ]
    | Some e ->
        [ "failed"; "exit: " ^ exit_class e.kind.classification; "code: " ^ e.kind.code ]
  in
  let recovery =
    match r.operation with
    | Read_only | Unapplied -> []
    | Acknowledged refs | Uncertain refs ->
        [
          "recovery: " ^ String.concat ", " (List.map (fun (k, id) -> k ^ " " ^ id) refs);
        ]
    | Unacknowledged { command_path; _ } ->
        [ "recovery: unknown_acknowledgment " ^ command_path ^ " (inspect_before_retry)" ]
  in
  let part k x = Option.to_list (Option.map (fun v -> k ^ ": " ^ line v) x) in
  let state =
    match r.outcome with
    | None -> []
    | Some x -> [ "state: " ^ line x.state ] @ part "id" x.id @ part "reason" x.reason
  in
  "outcome: "
  ^ String.concat "; " (head @ [ "effect: " ^ effect_name r.operation ] @ recovery @ state)

let render_text ?(short = false) r =
  let lines = Buffer.create 256 in
  let add msg =
    Buffer.add_string lines msg;
    Buffer.add_char lines '\n'
  in
  let final = r.error <> None || r.presentation = Outcome in
  if (not final) && r.outcome <> None then add (verdict r);
  let reference label ref_ =
    add
      (if short then label ^ " argv: " ^ compact (strings (argv ref_))
       else label ^ ": " ^ render_invocation ~executable:r.executable ref_)
  in
  Option.iter
    (fun e ->
      add ("error: " ^ e.kind.code ^ ": " ^ line e.message);
      if e.why <> e.message then add ("why: " ^ line e.why);
      if e.kind.classification = Connection then reference "doctor" r.doctor;
      Option.iter (reference "continuation") e.continuation)
    r.error;
  if r.primary <> "" then add r.primary;
  List.iter
    (fun i ->
      add
        ("issue: " ^ i.tag ^ ": " ^ line i.detail
        ^
        match i.at with
        | None -> ""
        | Some p -> " (" ^ line (compact (path_json p)) ^ ")"))
    r.issues;
  Option.iter
    (fun e -> Option.iter (fun d -> add ("details: " ^ line (compact d))) e.details)
    r.error;
  List.iter (fun (k, msg) -> add ("secondary: " ^ k.code ^ ": " ^ line msg)) r.secondary;
  List.iter (fun s -> add ("reminder: " ^ line s)) r.guidance.reminders;
  Option.iter (fun s -> add ("hint: " ^ s)) r.guidance.hint;
  if final then add (verdict r);
  Option.iter (fun s -> add ("instruction: " ^ line s)) r.guidance.instruction;
  Buffer.contents lines

let render ?(short = false) ?(emergency = false) format r =
  let envelope = envelope r in
  let exit_code =
    match r.error with None -> 0 | Some e -> exit_code e.kind.classification
  in
  let data =
    if format = Json || emergency then compact envelope ^ "\n" else render_text ~short r
  in
  let stdout, stderr =
    if format = Json || exit_code = 0 then (data, "") else ("", data)
  in
  { stdout; stderr; exit_code; envelope }

let measured result = String.length result.stdout + String.length result.stderr

let excess_detail r =
  r.error <> None
  && ((List.length (List.filter (( <> ) "") (String.split_on_char '\n' r.primary))
      + List.length r.issues + List.length r.secondary
      + match r.error with Some { details = Some _; _ } -> 1 | _ -> 0)
      > Limits.detail_lines
     || String.length r.primary + size (obj (diagnostics r)) > Limits.detail_bytes)
