open Protocol

(* The public decoder inspects untrusted bytes. It never resolves a command
   against the registry or treats an artifact manifest as a file capability. *)
let invalid () = raise (Contract_error "Invalid envelope field.")
let string = function `String s -> s | _ -> invalid ()

let int = function
  | `Int i ->
      natural i;
      i
  | _ -> invalid ()

let list = function `List xs -> xs | _ -> invalid ()
let fields = function `Assoc xs -> xs | _ -> invalid ()
let get xs k = match List.assoc_opt k xs with None -> invalid () | Some x -> x
let word xs k = string (get xs k)
let optional xs k f = Option.iter f (List.assoc_opt k xs)

let record value required allowed =
  let xs = fields value in
  check
    (List.for_all (fun k -> List.mem_assoc k xs) required
    && List.for_all (fun (k, _) -> List.mem k required || List.mem k allowed) xs)
    "Unexpected or missing fields.";
  xs

let choice x allowed = check (List.mem x allowed) "Unknown discriminant."

let digest x =
  let s = string x in
  check (String.length s = 64 && matches "[a-f0-9]+" s) "Invalid digest."

let path p = List.iter identifier (String.split_on_char ' ' p)

let invocation v =
  let r = record v [ "path"; "effects"; "args"; "flags" ] [ "passthrough" ] in
  choice (word r "effects") [ "read" ];
  path (word r "path");
  let tokens v = List.iter (fun s -> token (string s)) (list v) in
  tokens (get r "args");
  optional r "passthrough" tokens;
  let scalar = function
    | `String s -> token s
    | `Float _ | `Int _ -> ()
    | _ -> invalid ()
  in
  List.iter
    (fun (k, v) ->
      identifier k;
      match v with `Bool _ -> () | `List vs -> List.iter scalar vs | x -> scalar x)
    (fields (get r "flags"))

let check_recovery op v =
  limit Limits.recovery v;
  match word (fields v) "kind" with
  | "reported" ->
      let pairs = record v [ "kind"; "references" ] [] in
      let refs = list (get pairs "references") in
      if refs = [] then invalid ();
      List.iter
        (fun x ->
          let r = record x [ "kind"; "id" ] [] in
          identifier (word r "kind");
          identifier (word r "id"))
        refs
  | "unknown_acknowledgment" when op = "unknown" ->
      let r = record v [ "kind"; "commandPath"; "advice" ] [ "payloadHash" ] in
      path (word r "commandPath");
      choice (word r "advice") [ "inspect_before_retry" ];
      optional r "payloadHash" digest
  | _ -> invalid ()

let issues v =
  List.iter
    (fun item ->
      let i = record item [ "code"; "message" ] [ "path" ] in
      identifier (word i "code");
      summary (word i "code");
      summary (word i "message");
      optional i "path" (fun p ->
          List.iter (function `String _ -> () | v -> ignore (int v)) (list p)))
    (list v)

let error v =
  let r =
    record v
      [ "code"; "exitClass"; "message"; "why"; "secondary" ]
      [ "issues"; "details"; "doctor"; "continuation" ]
  in
  let cls = word r "exitClass" and code = word r "code" in
  identifier code;
  summary code;
  summary (word r "message");
  summary (word r "why");
  choice cls [ "failed"; "usage"; "connection"; "version" ];
  Option.iter
    (fun k -> choice cls [ exit_class k.classification ])
    (find_code kernel code);
  optional r "issues" issues;
  List.iter
    (fun x ->
      let p = record x [ "code"; "message" ] [] in
      if find_code kernel (word p "code") = None then invalid ();
      summary (word p "message"))
    (list (get r "secondary"));
  check (cls = "connection" = List.mem_assoc "doctor" r) "Invalid doctor.";
  let refs = List.filter (fun (k, _) -> k = "doctor" || k = "continuation") r in
  List.iter (fun (_, v) -> invocation v) refs;
  limit Limits.references (obj refs)

let payload v =
  match word (fields v) "kind" with
  | "inline" -> ignore (record v [ "kind"; "data" ] [])
  | "artifact" ->
      let r = record v [ "kind"; "summary"; "artifact" ] [ "spill" ] in
      let manifest = get r "artifact" in
      limit Limits.manifest manifest;
      let a =
        record manifest
          [ "path"; "format"; "mediaType"; "bytes"; "sha256"; "reason"; "contains" ]
          []
      in
      let p = word a "path" in
      text p;
      check
        ((not (Filename.is_relative p))
        && not (List.exists (fun x -> x = ".." || x = ".") (String.split_on_char '/' p)))
        "Expected an absolute artifact path.";
      media_type (word a "mediaType");
      ignore (int (get a "bytes"));
      digest (get a "sha256");
      (match word a "format" with
      | "binary" -> choice (word a "contains") [ "binary" ]
      | "text" | "json" -> choice (word a "contains") [ "response"; "data" ]
      | _ -> invalid ());
      let reason = word a "reason" in
      choice reason
        [
          "binary_request";
          "explicit_out";
          "stdout_budget_exceeded";
          "diagnostics_exceeded";
        ];
      check
        (reason = "stdout_budget_exceeded" = List.mem_assoc "spill" r)
        "Inconsistent spill.";
      optional r "spill" (fun v ->
          let s = record v [ "format"; "inlineBytes"; "maxBytes" ] [] in
          choice (word s "format") [ "json"; "text" ];
          let max = int (get s "maxBytes") in
          check
            (max >= Limits.minimum_output && int (get s "inlineBytes") > max)
            "Invalid spill size.")
  | _ -> invalid ()

let validate v =
  let ok = match get (fields v) "ok" with `Bool x -> x | _ -> invalid () in
  let r =
    record v
      ([ "ok"; "effect"; "reminders" ]
      @ if ok then [ "payload"; "issues" ] else [ "error" ])
      ([ "recovery"; "outcome"; "hint"; "instruction" ] @ if ok then [] else [ "payload" ])
  in
  optional r "outcome" (fun x ->
      limit Limits.outcome x;
      let o = record x [ "state" ] [ "reason"; "id" ] in
      List.iter (fun (_, s) -> text (string s)) o);
  let op = word r "effect" in
  choice op
    (if ok then [ "read"; "applied" ] else [ "read"; "not_applied"; "unknown"; "applied" ]);
  check
    (List.mem op [ "applied"; "unknown" ] = List.mem_assoc "recovery" r)
    "Invalid effect recovery.";
  optional r "recovery" (check_recovery op);
  let reminders = get r "reminders" in
  limit Limits.reminders reminders;
  let xs = list reminders in
  check (List.length xs <= 2 && unique xs) "Invalid reminders.";
  List.iter (fun x -> text (string x)) xs;
  optional r "hint" (fun x -> text (string x));
  optional r "instruction" (fun x ->
      if List.mem_assoc "hint" r then invalid ();
      text (string x);
      limit Limits.instruction x);
  optional r "payload" payload;
  optional r "issues" issues;
  optional r "error" error

let decode s =
  try
    let v = parse_json ~check_ecma:(fun value -> ignore (Ecma.envelope value)) s in
    validate v;
    Ok v
  with
  | Contract_error msg -> Error msg
  | Stack_overflow | Failure _ | Invalid_argument _ -> Error "Invalid JSON envelope."
