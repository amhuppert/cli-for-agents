open Protocol
open Command

(* Local delta. Payloads keep the reply data, so checked data choose their
   writer wherever they appear. *)
type payload =
  | Inline of data
  | Saved of { manifest : json; summary : data; spill : json option }

let payload_json = function
  | Inline d -> obj [ ("kind", str "inline"); ("data", d.body) ]
  | Saved { manifest; summary; spill } ->
      obj
        ([ ("kind", str "artifact"); ("artifact", manifest); ("summary", summary.body) ]
        @ opt "spill" Fun.id spill)

(* Local delta. A compact reply is projected from the original facts. Its
   payload follows the remaining fields and an existing error keeps its slot.
   [created] marks a delivery error replacing a success, which follows its
   payload. [listed] says whether that error has an issues member at all. *)
type form = Original | Compact of { created : bool; listed : bool }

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
  (* Local delta. The error's details were added after its construction. *)
  added_details : bool;
  form : form;
  (* Local delta. The original error came from [Ecma.refuse]. *)
  paired : bool;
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

let reserved_labels =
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

let is_reserved_label_line s =
  let rec skip i =
    if i = String.length s then i
    else
      let u = String.get_utf_8_uchar s i in
      if s.[i] <> '\n' && space (Uchar.to_int (Uchar.utf_decode_uchar u)) then
        skip (i + Uchar.utf_decode_length u)
      else i
  in
  let i = skip 0 in
  let lower = String.lowercase_ascii (String.sub s i (String.length s - i)) in
  List.exists (fun key -> String.starts_with ~prefix:(key ^ ":") lower) reserved_labels

(* The end of [s] without its trailing ECMAScript whitespace, as [trimEnd]. *)
let trimmed_length s =
  let rec scan i last =
    if i = String.length s then last
    else
      let u = String.get_utf_8_uchar s i in
      let next = i + Uchar.utf_decode_length u in
      scan next (if space (Uchar.to_int (Uchar.utf_decode_uchar u)) then last else next)
  in
  scan 0 0

(* The handler's primary body, trimmed and quoted for delivery. *)
let printed_primary s =
  let lines = String.split_on_char '\n' s in
  List.iter
    (fun s ->
      token s;
      check (line s = s) "Invalid line separator.")
    lines;
  String.sub s 0 (trimmed_length s)
  |> String.split_on_char '\n'
  |> List.map (fun s -> if is_reserved_label_line s then "| " ^ s else s)
  |> String.concat "\n"

let printed_text_bytes s =
  match printed_primary s with "" -> 0 | body -> String.length body + 1

let rendered d = match d.render with None -> structural d.body | Some f -> f ()

let primary offline d =
  let s = rendered d in
  if not offline then printed_primary s
  else (
    List.iter token (String.split_on_char '\n' s);
    let rec trim i =
      if i > 0 && (s.[i - 1] = '\n' || s.[i - 1] = ' ') then trim (i - 1) else i
    in
    String.sub s 0 (trim (String.length s)))

let references doctor e =
  (if e.kind.classification = Connection then [ ("doctor", invocation_json doctor) ]
   else [])
  @ opt "continuation" invocation_json e.continuation

let assemble (cli : _ Registry.cli) emit (completed : Execution.completed) fallback =
  let report = completed.report in
  let meta, data, binary, err, issues, paired =
    match report.result with
    | Ok s -> (s.meta, Some s.data, s.binary, None, s.issues, false)
    | Error r -> (r.meta, r.extra, None, Some r.error, r.error.issues, r.paired)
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
  (* Local delta. A conflict on an original error replaces its details in place
     with [domain] then [conflict]. Details given to an error without them come
     after its constructed fields. An error constructed after success has them
     from construction. *)
  let error, added_details =
    match (error, selected.conflict) with
    | Some e, Some conflict ->
        let original = Option.is_some err in
        let domain = if original then e.details else None in
        ( Some
            {
              e with
              details =
                Some (obj (opt "domain" Fun.id domain @ [ ("conflict", conflict) ]));
            },
          original && domain = None )
    | _ -> (error, false)
  in
  {
    executable = cli.name;
    doctor = cli.doctor;
    operation = report.operation;
    presentation = completed.presentation;
    primary;
    payload = Option.map (fun d -> Inline d) data;
    binary;
    error;
    secondary;
    issues = issues @ selected.issues;
    outcome = meta.outcome;
    guidance = selected;
    added_details;
    form = Original;
    paired;
  }

(* Local delta. The member order of an error depends on its origin. A domain error has its own message,
   issues, details and why before code and class. A kernel error appends its
   catalog explanation after the class and puts any other reason after the
   message. Guidance extends the error's own issues in place. Issues, added
   details, references and secondary failures otherwise follow those fields.

   A compact error drops details and its own issues and keeps the remaining
   fields in place. Issues, when listed, follow secondary on an existing error
   and precede it on a created one.

   A paired error from [Ecma.refuse] puts its details before its own issues and
   writes each of those issues, wherever listed, as code, path and message.
   Guidance and library issues keep their member order. *)
let error_json r (e : error) =
  let issue i =
    match i.at with
    | Some p when r.paired && List.memq i e.issues ->
        obj [ ("code", str i.tag); ("path", path_json p); ("message", str i.detail) ]
    | _ -> issue_json i
  in
  let issues = [ ("issues", `List (List.map issue r.issues)) ] in
  let why = [ ("why", str e.why) ] in
  let classified =
    [ ("code", str e.kind.code); ("exitClass", str (exit_class e.kind.classification)) ]
  in
  let constructed own kept =
    if r.paired then kept @ own @ why @ classified
    else if not (List.mem e.kind kernel) then own @ kept @ why @ classified
    else if e.why = e.kind.description then own @ kept @ classified @ why
    else why @ own @ kept @ classified
  in
  let secondary =
    [
      ( "secondary",
        `List
          (List.map
             (fun ((k : error_kind), msg) ->
               obj [ ("code", str k.code); ("message", str msg) ])
             r.secondary) );
    ]
  in
  let message = ("message", str e.message) in
  match r.form with
  | Original ->
      let own = if e.issues = [] then [] else issues in
      let details = opt "details" Fun.id e.details in
      let kept, added = if r.added_details then ([], details) else (details, []) in
      obj
        ((message :: constructed own kept)
        @ added @ references r.doctor e
        @ (if own = [] then issues else [])
        @ secondary)
  | Compact { created; listed } ->
      let listed = if listed then issues else [] in
      obj
        ((message :: constructed [] [])
        @
        if created then listed @ secondary else references r.doctor e @ secondary @ listed
        )

let envelope r =
  let head =
    [ ("ok", `Bool (r.error = None)); ("effect", str (effect_name r.operation)) ]
    @ opt "recovery" Fun.id (recovery_of r.operation)
  in
  let payload = opt "payload" payload_json r.payload in
  let outcome = opt "outcome" outcome_json r.outcome in
  let reminders = [ ("reminders", strings r.guidance.reminders) ] in
  let hint = opt "hint" str r.guidance.hint in
  let instruction = opt "instruction" str r.guidance.instruction in
  let required =
    match r.error with
    | None -> [ ("issues", `List (List.map issue_json r.issues)) ]
    | Some e -> [ ("error", error_json r e) ]
  in
  obj
    (match r.form with
    | Original -> head @ payload @ outcome @ reminders @ hint @ instruction @ required
    | Compact { created = false; _ } ->
        head @ outcome @ reminders @ instruction @ required @ payload @ hint
    | Compact { created = true; _ } ->
        head @ outcome @ reminders @ instruction @ payload @ required @ hint)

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

(* Local delta. One attempted reply: the JSON stream, or the printed text in the
   three sections: lead, body and trail. Each printed line
   costs its UTF-8 bytes plus one LF. Text is measured here and joined only when
   it is displayed or saved whole. A compact text reply is composed from groups
   of lines that delivery has already measured. *)
type printed =
  | Serialized of string
  | Lines of {
      lead : string list;
      body : string list;
      trail : string list;
      body_lines : int;
      body_bytes : int;
    }
  | Composed of string list list

type attempt = {
  sent : json;
  status : int;
  on_stdout : bool;
  printed : printed;
  length : int;
}

let line_bytes lines = List.fold_left (fun n s -> n + String.length s + 1) 0 lines

let sections ~short r =
  let lead = ref [] and body = ref [] and trail = ref [] in
  let add part s = part := s :: !part in
  let final = r.error <> None || r.presentation = Outcome in
  if (not final) && r.outcome <> None then add lead (verdict r);
  let reference label ref_ =
    add lead
      (if short then label ^ " argv: " ^ compact (strings (argv ref_))
       else label ^ ": " ^ render_invocation ~executable:r.executable ref_)
  in
  Option.iter
    (fun e ->
      add lead ("error: " ^ e.kind.code ^ ": " ^ line e.message);
      if e.why <> e.message then add lead ("why: " ^ line e.why);
      if e.kind.classification = Connection then reference "doctor" r.doctor;
      Option.iter (reference "continuation") e.continuation)
    r.error;
  (* The primary keeps its blank lines. An empty primary has none. *)
  if r.primary <> "" then List.iter (add body) (String.split_on_char '\n' r.primary);
  let issues = if r.error = None then trail else body in
  List.iter
    (fun i ->
      add issues
        ("issue: " ^ i.tag ^ ": " ^ line i.detail
        ^
        match i.at with
        | None -> ""
        | Some p -> " (" ^ line (compact (path_json p)) ^ ")"))
    r.issues;
  let detail d = if r.paired then Ecma.envelope d else compact d in
  Option.iter
    (fun e -> Option.iter (fun d -> add body ("details: " ^ line (detail d))) e.details)
    r.error;
  List.iter
    (fun (k, msg) -> add trail ("secondary: " ^ k.code ^ ": " ^ line msg))
    r.secondary;
  List.iter (fun s -> add trail ("reminder: " ^ line s)) r.guidance.reminders;
  Option.iter (fun s -> add trail ("hint: " ^ s)) r.guidance.hint;
  if final then add trail (verdict r);
  Option.iter (fun s -> add trail ("instruction: " ^ line s)) r.guidance.instruction;
  let body = List.rev !body in
  Lines
    {
      lead = List.rev !lead;
      body;
      trail = List.rev !trail;
      body_lines = List.length body;
      body_bytes = line_bytes body;
    }

(* Local delta. An envelope carrying checked data is written whole by their
   encoder, so its strings never reach bytes in WTF-8. A paired error uses the
   same writer, which keeps DEL literal. *)
let serialize r v =
  match r.payload with
  | _ when r.paired -> Ecma.envelope v
  | Some (Inline { ecma = Some _; _ } | Saved { summary = { ecma = Some _; _ }; _ }) ->
      Ecma.envelope v
  | _ -> compact v

let status r = match r.error with None -> 0 | Some e -> exit_code e.kind.classification

(* An emergency reply is the compact JSON envelope on the text channel. *)
let attempt ?(emergency = false) format r =
  let sent = envelope r in
  let status = status r in
  let printed =
    if format = Json || emergency then Serialized (serialize r sent ^ "\n")
    else sections ~short:false r
  in
  let length =
    match printed with
    | Serialized s -> String.length s
    | Lines t -> line_bytes t.lead + t.body_bytes + line_bytes t.trail
    | Composed groups -> List.fold_left (fun n g -> n + line_bytes g) 0 groups
  in
  { sent; status; on_stdout = format = Json || status = 0; printed; length }

(* Local delta. A text reply of measured groups. Its envelope, exit and channel
   come from [r], however its lines were chosen. *)
let composed r groups length =
  let status = status r in
  { sent = envelope r; status; on_stdout = status = 0; printed = Composed groups; length }

let to_result a =
  let join groups =
    let b = Buffer.create a.length in
    List.iter
      (List.iter (fun s ->
           Buffer.add_string b s;
           Buffer.add_char b '\n'))
      groups;
    Buffer.contents b
  in
  let data =
    match a.printed with
    | Serialized s -> s
    | Lines t -> join [ t.lead; t.body; t.trail ]
    | Composed groups -> join groups
  in
  if a.on_stdout then
    { stdout = data; stderr = ""; exit_code = a.status; envelope = a.sent }
  else { stdout = ""; stderr = data; exit_code = a.status; envelope = a.sent }

let measured result = String.length result.stdout + String.length result.stderr

(* Local delta. The body limits of a failure: the command's failure detail
   allowance in bytes with no line limit, else four lines and 2,048 bytes. *)
let detail_limits = function
  | Some bytes -> (max_int, bytes)
  | None -> (Limits.detail_lines, Limits.detail_bytes)

(* Local delta. Only a text failure exceeds the diagnostic limit: a body over
   its [detail_limits], or over four original secondary failures. *)
let detail_overflow ~failure_detail r a =
  let lines, bytes = detail_limits failure_detail in
  match a.printed with
  | Lines t when r.error <> None ->
      t.body_lines > lines || t.body_bytes > bytes
      || List.length r.secondary > Limits.detail_lines
  | _ -> false
