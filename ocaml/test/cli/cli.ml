open Cli_for_agents
open Yojson.Basic.Util

let input =
  let open Input in
  let+ filter = optional (flag ~file_max:128 "filter" "Log filter." (string ()))
  and+ next = default "false" (flag "next" "Read the second match." bool) in
  (Option.value ~default:"all" filter, next)

let read_logs request () (filter, next) =
  if next then ok (json (page ~total:2 [ `String (filter ^ " 2") ]))
  else
    let more = request.read [ "log"; "read"; "--filter=" ^ filter; "--next" ] in
    ok
      ~guidance:(Guidance.hint more "Continue")
      (json (page ~total:2 ~more [ `String (filter ^ " 1") ]))

let logs =
  let guidance _ () report =
    let reminder id priority text =
      Guidance.reminder ~id ~commands:[ "log read" ] ~priority (fun () -> Some text)
    in
    Guidance.evaluate ~command:report.command_path ~on_fire:ignore
      [
        reminder "info" 1 "Check info";
        reminder "warnings" 2 "Check warnings";
        reminder "errors" 3 "Check errors";
      ]
      ()
  in
  command
    ~context:(context ~guidance (fun _ -> Ok ()))
    ~input ~output:Artifact
    ~examples:[ ([], "Read the first match.") ]
    (doc "log read" "Read matching logs.")
    (read (lazy read_logs))

let exercise directory =
  let cli =
    create ~name:"probe" ~version:"1" ~globals:(Input.pure ()) ~on_conflict:ignore
      ~groups:[ doc "log" "Inspect logs." ]
      ~doctor:[ "log"; "read" ]
      ~artifacts:{ directory; forbidden_roots = [] }
      ~max_bytes:Limits.minimum_output [ logs ]
  in
  let path =
    help_node cli "log" |> member "children" |> index 0 |> member "path" |> to_string
  in
  assert (path = "log read");
  assert (help_node cli path |> member "effects" = `String "read");
  let invoke args =
    let result = run cli ("--json" :: args) in
    if result.exit_code <> 0 then failwith (result.stdout ^ result.stderr);
    assert (String.length result.stdout <= Limits.minimum_output);
    Result.get_ok (decode_envelope result.stdout)
  in
  let file = Filename.concat directory "filter" in
  Out_channel.with_open_bin file (fun out -> output_string out "worker");
  let args = [ "log"; "read"; "--filter-file"; file ] in
  let conflict = run cli (args @ [ "--filter=other"; "--json" ]) in
  assert (conflict.exit_code <> 0);
  assert (conflict.envelope |> member "error" |> member "code" = `String "KERNEL_USAGE");
  let first = invoke args in
  let data = first |> member "payload" |> member "data" in
  assert (data |> member "items" = `List [ `String "worker 1" ]);
  let omission = member "omission" data in
  assert (member "truncated" omission = `Bool true);
  let next = read_invocation cli [ "log"; "read"; "--filter=worker"; "--next" ] in
  assert (member "reveal" omission = invocation_json next);
  let hint = "Continue: " ^ render_invocation ~executable:"probe" next in
  assert (member "hint" first = `String hint);
  assert (
    member "reminders" first = `List [ `String "Check errors"; `String "Check warnings" ]);
  let saved = invoke (argv next @ [ "--out=page.json" ]) in
  let artifact = saved |> member "payload" |> member "artifact" in
  assert (member "reason" artifact = `String "explicit_out");
  let page = Yojson.Basic.from_file (member "path" artifact |> to_string) in
  assert (member "items" page = `List [ `String "worker 2" ]);
  assert (page |> member "omission" |> member "truncated" = `Bool false)

let () =
  let dir = Filename.temp_dir "cli-" "" in
  Fun.protect
    (fun () -> exercise dir)
    ~finally:(fun () ->
      Array.iter (fun name -> Sys.remove (Filename.concat dir name)) (Sys.readdir dir);
      Unix.rmdir dir)
