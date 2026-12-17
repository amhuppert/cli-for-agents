open Protocol
open Command
open Registry

let invoke ?format ?(host = Host.unix) ?(env = Sys.getenv_opt)
    ?(cancelled = fun () -> false) ~emit cli args =
  let observed, explicit = Parse.split_flags args in
  (match (format, explicit) with
  | Some a, Some b when a <> b ->
      raise (Contract_error "Requested format contradicts --json.")
  | _ -> ());
  let format = Option.value ~default:observed format in
  let valid_budget = safe_int cli.max_bytes && cli.max_bytes >= Limits.minimum_output in
  let budget = if valid_budget then cli.max_bytes else Limits.default_output in
  let route =
    if valid_budget then Parse.resolve cli.routing args
    else
      Parse.Invalid
        (issue usage.code "Output budget must be a safe integer of at least 8192 bytes.")
  in
  let done_, fallback, out =
    match route with
    | Invalid i ->
        ( Execution.skipped cli (Error (refuse (diagnostic ~issues:[ i ] usage))),
          None,
          None )
    | Offline route ->
        let value, body = Help.offline cli host env cancelled route in
        ( Execution.skipped ~offline:true cli
            (ok (data ~text:(fun _ -> body) Fun.id value)),
          None,
          None )
    | Run ((_, e), s) ->
        let done_ = Execution.execute cli host env cancelled emit e s in
        let fallback =
          if e.validation && Result.is_ok done_.report.result then fallback cli e s
          else None
        in
        (done_, fallback, s.out)
  in
  let response = Response.assemble cli emit done_ fallback in
  Delivery.deliver ~host ~cancel:cancelled ~format ~budget ~policy:done_.policy ~out
    response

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

let main cli =
  let stopped = ref false in
  let stop = Sys.Signal_handle (fun _ -> stopped := true) in
  Sys.set_signal Sys.sigint stop;
  Sys.set_signal Sys.sigterm stop;
  Sys.set_signal Sys.sigpipe Sys.Signal_ignore;
  let r = run ~cancelled:(fun () -> !stopped) cli (List.tl (Array.to_list Sys.argv)) in
  let stdout_ok = drain Unix.stdout r.stdout in
  let stderr_ok = drain Unix.stderr r.stderr in
  exit (if r.exit_code = 0 && not (stdout_ok && stderr_ok) then 1 else r.exit_code)
