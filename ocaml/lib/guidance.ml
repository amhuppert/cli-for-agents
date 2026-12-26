open Protocol

type t = Hint : 'a invocation * string -> t | Instruction of string * string

let hint r action =
  summary action;
  limit Limits.references (obj [ ("invocation", invocation_json r) ]);
  Hint (r, action)

let instruction ~owner message =
  identifier owner;
  text message;
  limit Limits.instruction (obj [ ("ownerId", str owner); ("text", str message) ]);
  Instruction (owner, message)

type candidate = Reminder of int * string | Steering of t

type 's rule = {
  id : string;
  commands : string list;
  evidence : string option;
  decide : 's -> candidate option;
}

let rule ?evidence ~id ~commands decide =
  identifier id;
  summary id;
  Option.iter summary evidence;
  check (commands <> [] && unique commands) "Expected distinct rule targets.";
  List.iter command_path commands;
  { id; commands; evidence; decide }

(* The compact JSON array [{"ruleId":id,"text":text}, ...], without priority or
   evidence. A candidate must fit alone and the selected set must fit together, both by
   this measurement. The response itself carries only the text strings. *)
let fit reminders =
  size
    (`List
       (List.map
          (fun (id, msg) -> obj [ ("ruleId", str id); ("text", str msg) ])
          reminders))
  <= Limits.reminders

let reminder ?evidence ~id ~commands ~priority f =
  rule ?evidence ~id ~commands (fun s ->
      Option.map
        (fun msg ->
          text msg;
          check (fit [ (id, msg) ]) "Serialized JSON exceeds its byte limit.";
          Reminder (priority, msg))
        (f s))

let steering ~id ~commands f =
  rule ~id ~commands (fun s -> Option.map (fun t -> Steering t) (f s))

type batch = {
  command : string;
  candidates : (string * candidate) list;
  events : json list;
  issues : issue list;
}

let firings b = b.events
let candidates b = b.candidates

let evaluate ~command ~on_fire rules state =
  check (unique (List.map (fun r -> r.id) rules)) "Duplicate guidance rule.";
  let matches =
    List.filter_map
      (fun r ->
        if not (List.mem command r.commands) then None
        else
          Option.map
            (fun c ->
              let tier =
                match c with
                | Reminder _ -> "reminder"
                | Steering (Hint _) -> "hint"
                | Steering (Instruction _) -> "instruction"
              in
              ( (r.id, c),
                obj
                  ([
                     ("type", str "guidance.rule_fired");
                     ("commandPath", str command);
                     ("ruleId", str r.id);
                     ("tier", str tier);
                   ]
                  @ opt "evidence" str r.evidence) ))
            (r.decide state))
      rules
  in
  let candidates, events = List.split matches in
  let issues =
    List.filter_map
      (fun e ->
        try
          on_fire e;
          None
        with _ ->
          Some
            (issue
               ~path:[ Key "guidance"; Key "firingSink" ]
               guidance.code "Guidance firing sink failed."))
      events
  in
  { command; candidates; events; issues }

type selection = {
  reminders : string list;
  hint : string option;
  instruction : string option;
  conflict : json option;
  issues : issue list;
  failures : (error_kind * string) list;
}

let select ~executable ~command ~valid ~on_conflict ~authored ~fallback batch =
  let failures = ref [] in
  let invalid msg = failures := (contract, msg) :: !failures in
  let candidates, issues =
    match batch with
    | None -> ([], [])
    | Some b when b.command <> command ->
        invalid "Wrong guidance command.";
        ([], [])
    | Some b ->
        (List.sort (fun (x, _) (y, _) -> String.compare x y) b.candidates, b.issues)
  in
  let issues = ref issues in
  let chosen = ref None and required = ref [] in
  let add rule = function
    | Hint (r, action) ->
        if not (valid (invocation_json r) (argv r)) then
          invalid "Hint references an invalid invocation."
        else if !chosen = None then
          chosen := Some (action ^ ": " ^ render_invocation ~executable r)
    | Instruction (owner, msg) ->
        let provenance =
          match rule with
          | None -> obj [ ("kind", str "handler"); ("ownerId", str owner) ]
          | Some id ->
              obj
                [ ("kind", str "rule"); ("ruleId", str id); ("commandPath", str command) ]
        in
        required :=
          ( msg,
            obj
              [
                ("instruction", obj [ ("ownerId", str owner); ("text", str msg) ]);
                ("provenance", provenance);
              ] )
          :: !required
  in
  Option.iter (add None) authored;
  let reminders =
    List.filter_map
      (function
        | id, Steering v ->
            add (Some id) v;
            None
        | id, Reminder (priority, msg) -> Some (priority, id, msg))
      candidates
  in
  Option.iter (add None) fallback;
  let reminders =
    List.sort
      (fun (a, i, _) (b, j, _) ->
        let c = compare b a in
        if c = 0 then compare i j else c)
      reminders
    |> List.fold_left
         (fun xs (_, id, msg) ->
           if List.length xs >= 2 || List.exists (fun (_, s) -> s = msg) xs then xs
           else xs @ [ (id, msg) ])
         []
  in
  let reminders =
    if fit reminders then List.map snd reminders
    else (
      invalid "Selected reminders exceed their combined protocol limit.";
      [])
  in
  let instruction, conflict =
    match List.sort_uniq compare (List.map fst !required) with
    | [] -> (None, None)
    | [ msg ] -> (Some msg, None)
    | _ ->
        let conflict = obj [ ("instructions", `List (List.rev_map snd !required)) ] in
        (try
           on_conflict
             (obj
                [
                  ("type", str "guidance.conflict");
                  ("commandPath", str command);
                  ("conflict", conflict);
                ])
         with _ ->
           issues :=
             !issues
             @ [
                 issue
                   ~path:[ Key "guidance"; Key "conflictSink" ]
                   guidance.code "Guidance conflict sink failed.";
               ]);
        ( Some "Stop and report conflicting required instructions before continuing.",
          Some conflict )
  in
  let failures =
    (if conflict = None then [] else [ (guidance, "Required instructions conflict.") ])
    @ List.rev !failures
  in
  {
    reminders;
    hint = (if instruction = None then !chosen else None);
    instruction;
    conflict;
    issues = !issues;
    failures;
  }
