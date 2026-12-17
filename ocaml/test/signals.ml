open Cli_for_agents

(* One byte on a dedicated descriptor tells the parent when dispatch has
   begun, so the signal cannot race process startup. *)
let child () =
  let ready = Unix.out_channel_of_descr Unix.stderr in
  let input = Input.pure () and examples = [ ([], "Run.") ] in
  let inspect =
    command ~input ~examples ~context:none (doc "inspect" "Read.")
      (read (lazy (fun _ () () -> ok (json `Null))))
  in
  let wait =
    command ~input ~examples ~context:none (doc "wait" "Wait.")
      (write
         (lazy
           (fun request () () ->
             output_char ready 'R';
             flush ready;
             Host.sleep request.host ~cancelled:request.cancelled 3.;
             if request.cancelled () then raise Host.Cancelled;
             failwith "Signal did not arrive.")))
  in
  main
    (create ~name:"signals" ~version:"1" ~globals:input ~doctor:[ "inspect" ]
       ~artifacts:{ directory = "out"; forbidden_roots = [] }
       [ inspect; wait ])

let child_process command =
  let output, stdout = Unix.pipe ~cloexec:true () in
  let ready, stderr = Unix.pipe ~cloexec:true () in
  let pid =
    Unix.create_process Sys.executable_name
      [| Sys.executable_name; command; "--json" |]
      Unix.stdin stdout stderr
  in
  Unix.close stdout;
  Unix.close stderr;
  (pid, Unix.in_channel_of_descr output, Unix.in_channel_of_descr ready)

let cancelled signal =
  let pid, out, err = child_process "wait" in
  assert (input_char err = 'R');
  Unix.kill pid signal;
  let message = In_channel.input_all out in
  let _, status = Unix.waitpid [] pid in
  assert (status = Unix.WEXITED 1 && In_channel.input_all err = "");
  close_in out;
  close_in err;
  match decode_envelope message with
  | Error why -> failwith why
  | Ok v ->
      let open Yojson.Basic.Util in
      assert (member "effect" v = `String "unknown");
      assert (member "commandPath" (member "recovery" v) = `String "wait");
      assert (member "code" (member "error" v) = `String "KERNEL_CANCELLED")

let closed_pipe () =
  let input, output = Unix.pipe ~cloexec:true () in
  Unix.close input;
  let pid =
    Unix.create_process Sys.executable_name
      [| Sys.executable_name; "inspect" |]
      Unix.stdin output Unix.stderr
  in
  Unix.close output;
  assert (snd (Unix.waitpid [] pid) = Unix.WEXITED 0)

let () =
  if Array.length Sys.argv > 1 then child ()
  else (
    cancelled Sys.sigterm;
    cancelled Sys.sigint;
    closed_pipe ();
    print_endline "Signal and broken pipe checks passed.")
