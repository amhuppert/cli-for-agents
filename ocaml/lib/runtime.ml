open Protocol
open Command
open Registry

(* Local delta. The facts [main] reports for an unplanned spill. A
   module keeps these labels from shadowing existing public ones. *)
module Spill = struct
  type t = {
    command_path : string;
    level : string option;
    format : format;
    inline_bytes : int;
    max_bytes : int;
  }
end

let format_name = function Json -> "json" | Text -> "text"

let valid_budget cli = safe_int cli.max_bytes && cli.max_bytes >= Limits.minimum_output
let budget_message = "Output budget must be a safe integer of at least 8192 bytes."

(* Local delta. Output is planned when the selected level is artifact-eligible
   or, with no selected level, the command declares [Artifact]. A validation
   twin plans none. *)
let planned (e : _ entry) (s : Parse.selection) =
  (not e.validation)
  && match s.level with None -> e.model.output = Artifact | Some _ -> s.artifact_level

(* Local delta. [on_spill] hears once, after delivery finalizes the result, of a
   committed command whose attempted inline bytes exceed the budget with no
   binary body, no explicit destination and no planned output. *)
let respond ?on_spill ~host ~env ~cancelled ~emit ~format ~budget cli
    (route : _ Parse.resolution) =
  (* Local delta. [level] is the selected level's eligibility bit, never set
     for a validation twin. *)
  let done_, fallback, out, level, failure_detail =
    match route with
    | Invalid i ->
        ( Execution.skipped cli (Error (refuse (diagnostic ~issues:[ i ] usage))),
          None,
          None,
          false,
          None )
    | Offline route ->
        let value, body = Help.offline cli host env cancelled route in
        ( Execution.skipped ~offline:true cli
            (ok (data ~text:(fun _ -> body) Fun.id value)),
          None,
          None,
          false,
          None )
    | Run ((n, e), s) ->
        emit
          (obj
             ([
                ("type", str "command.resolve");
                ("commandPath", str n.doc.path);
                ("format", str (format_name format));
              ]
             @ opt "level" str s.level));
        let done_ = Execution.execute cli host env cancelled emit e s in
        let fallback =
          if e.validation && Result.is_ok done_.report.result then fallback cli e s
          else None
        in
        let (Command c) = e.command in
        (done_, fallback, s.out, s.artifact_level && not e.validation, c.failure_detail)
  in
  let budget =
    match route with
    | Run ((_, { command = Command { max_bytes = Some own; _ }; _ }), _) -> own
    | _ -> budget
  in
  let response = Response.assemble cli emit done_ fallback in
  let result, inline_bytes =
    Delivery.deliver ~host ~cancel:cancelled ~format ~budget ~policy:done_.policy ~out
      ~level ~failure_detail response
  in
  (match route with
  | Run ((n, e), s)
    when inline_bytes > budget && response.binary = None && s.out = None
         && not (planned e s) -> (
      (* The testkit observes every such spill, with or without [on_spill]. *)
      emit
        (obj
           ([ ("type", str "output.spill"); ("commandPath", str n.doc.path) ]
           @ opt "level" str s.level
           @ [
               ("format", str (format_name format));
               ("inlineBytes", `Int inline_bytes);
               ("maxBytes", `Int budget);
             ]));
      try
        Option.iter
          (fun notify ->
            notify
              {
                Spill.command_path = n.doc.path;
                level = s.level;
                format;
                inline_bytes;
                max_bytes = budget;
              })
          on_spill
      with _ -> ())
  | _ -> ());
  result

(* Local delta. A read
   whose effective format is JSON may export data at any selected level. A
   validation twin is registered as a read. *)
let resolve format cli args =
  Parse.resolve
    ~json_export:(fun (_, e) -> format = Json && not e.writes)
    cli.routing args

let invoke ?on_spill ?format ?(host = Host.unix) ?(env = Sys.getenv_opt)
    ?(cancelled = fun () -> false) ~emit cli args =
  let observed, explicit = Parse.split_flags args in
  (match (format, explicit) with
  | Some a, Some b when a <> b ->
      raise (Contract_error "Requested format contradicts --json.")
  | _ -> ());
  let format = Option.value ~default:observed format in
  let valid = valid_budget cli in
  let budget = if valid then cli.max_bytes else Limits.default_output in
  let route =
    if valid then resolve format cli args
    else Parse.Invalid (issue usage.code budget_message)
  in
  respond ?on_spill ~host ~env ~cancelled ~emit ~format ~budget cli route

let run ?host ?env ?cancelled cli args =
  invoke ?host ?env ?cancelled ~emit:ignore cli args

let drain fd s =
  let rec send offset =
    if offset < String.length s then
      try
        let n = Unix.write_substring fd s offset (String.length s - offset) in
        if n = 0 then false else send (offset + n)
      with
      | Unix.Unix_error (Unix.EINTR, _, _) -> send offset
      | Unix.Unix_error (Unix.EPIPE, _, _) -> true
      | Unix.Unix_error _ -> false
    else true
  in
  send 0

let finish ~stdout ~stderr code =
  let stdout_ok = drain Unix.stdout stdout in
  let stderr_ok = drain Unix.stderr stderr in
  exit (if code = 0 && not (stdout_ok && stderr_ok) then 1 else code)

let cooperative () =
  let stopped = ref false in
  let stop = Sys.Signal_handle (fun _ -> stopped := true) in
  Sys.set_signal Sys.sigint stop;
  Sys.set_signal Sys.sigterm stop;
  Sys.set_signal Sys.sigpipe Sys.Signal_ignore;
  fun () -> !stopped

(* Local delta. [on_spill], and [argv] for a caller that tests this entry point. *)
let main ?on_spill ?argv cli =
  let args =
    match argv with Some args -> args | None -> List.tl (Array.to_list Sys.argv)
  in
  let cancelled = cooperative () in
  let r = invoke ?on_spill ~cancelled ~emit:ignore cli args in
  finish ~stdout:r.stdout ~stderr:r.stderr r.exit_code
