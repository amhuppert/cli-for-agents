(* [main] through the public API with one small real command. Every scenario runs in a
   forked child with its own stdin, stdout and stderr. *)

open Cli_for_agents

let fail fmt = Printf.ksprintf failwith fmt
let member = Yojson.Basic.Util.member

let contains s part =
  let n = String.length part in
  let rec at i = i + n <= String.length s && (String.sub s i n = part || at (i + 1)) in
  at 0

let pairs =
  let input = Input.(optional (flag ~file_max:64 "label" "Label to echo." (string ()))) in
  command ~output:Artifact ~context:none ~input
    ~examples:[ ([ "--label=a" ], "Echo a label.") ]
    (doc "step pairs" "Echo a label.")
    (read
       (lazy
         (fun _ () label ->
           match label with
           | Some "boom" -> failwith "boom"
           | l -> ok (json (`String (Option.value ~default:"none" l))))))

let cli ?(max_bytes = Limits.minimum_output) directory =
  create ~name:"probe" ~version:"3" ~globals:(Input.pure ())
    ~groups:[ doc "step" "Steps." ]
    ~doctor:[ "step"; "pairs" ]
    ~artifacts:{ directory; forbidden_roots = [] }
    ~max_bytes [ pairs ]

(* Spill notification. One handler behind each output declaration, with levels that
   are and are not artifact-eligible, plus a mutation whose twin previews a large
   value. *)
let probe_failed = error_kind "PROBE_FAILED" Failed "The probe failed."

type kind = Data | Refuse | Blob

let fill_input =
  Input.(
    let+ size = default "0" (flag "size" "Bytes to print." (integer ~min:0 ()))
    and+ kind =
      default "data"
        (flag "kind" "Reply kind."
           (enum [ ("data", Data); ("refuse", Refuse); ("blob", Blob) ]))
    in
    (size, kind))

let fill _ () (size, kind) =
  let text = "\u{e9}" ^ String.make size 'x' in
  match kind with
  | Data -> ok (json (`String text))
  | Refuse ->
      Error
        (refuse
           (error ~details:(`Assoc [ ("text", `String text) ]) probe_failed "Refused."))
  | Blob ->
      binary ~basename:"probe.bin" ~media_type:"application/octet-stream"
        ~summary:(json (`String text))
        "bytes"

let filler ?output path =
  command ?output ~context:none ~input:fill_input
    ~examples:[ ([ "--size=1" ], "Fill.") ]
    (doc path "Fill.")
    (read
       ~levels:
         [
           level ~selectors:[ "brief" ] "brief" (lazy fill);
           level ~selectors:[ "full" ] ~artifact:true "full" (lazy fill);
         ]
       (lazy fill))

let apply =
  let p =
    payload ~text_input:("value", "value", "Value.") ~max_bytes:64
      ~examples:[ (`Assoc [ ("value", `String "a") ], "A value.") ]
      (lazy (fun _ -> Ok ()))
  in
  command ~output:Artifact ~context:none ~input:(Input.pure ())
    ~examples:[ ([ "--value=a" ], "Apply.") ]
    (doc "step apply" "Apply.")
    (mutation ~check:"step check" p
       ~prepare:
         (lazy
           (fun _ () () () -> Ok (prepared ~preview:(`String (String.make 9000 'x')) ())))
       ~commit:
         (lazy
           (fun _ () () ~hash:_ () ->
             Applied (recovery ("probe", "1") [], ok (json `Null)))))

let spill_cli ?(max_bytes = Limits.minimum_output) directory =
  create ~name:"probe" ~version:"3" ~globals:(Input.pure ())
    ~groups:[ doc "step" "Steps." ]
    ~doctor:[ "step"; "fill" ] ~errors:[ probe_failed ]
    ~artifacts:{ directory; forbidden_roots = [] }
    ~max_bytes
    [
      filler "step fill";
      filler ~output:Artifact "step dump";
      filler ~output:Binary "step blob";
      apply;
    ]

(* A required global that only the environment supplies. *)
let keyed directory =
  let globals = Input.(required (flag ~env:"PROBE_KEY" "key" "Key." (string ()))) in
  create ~name:"probe" ~version:"3" ~globals
    ~groups:[ doc "step" "Steps." ]
    ~doctor:[ "step"; "key" ]
    ~artifacts:{ directory; forbidden_roots = [] }
    ~max_bytes:Limits.minimum_output
    [
      command ~context:none ~input:(Input.pure ())
        ~examples:[ ([], "Measure the key.") ]
        (doc "step key" "Measure the key.")
        (read
           (lazy (fun request () () -> ok (json (`Int (String.length request.globals))))));
    ]

let show (s : Spill.t) =
  Printf.sprintf "%s|%s|%s|%d|%d\n" s.command_path
    (Option.value ~default:"-" s.level)
    (match s.format with Json -> "json" | Text -> "text")
    s.inline_bytes s.max_bytes

let send fd s = ignore (Unix.write_substring fd s 0 (String.length s))

type outcome = {
  stdout : string;
  stderr : string;
  notes : string;
  status : Unix.process_status;
}

let read_all fd =
  let ic = Unix.in_channel_of_descr fd in
  let s = In_channel.input_all ic in
  In_channel.close ic;
  s

(* [gone] is a reader of stdout that has left before the child writes. *)
let child ?stdin ?(close_stdout = false) ?(gone = false) body =
  flush_all ();
  let out_r, out_w = Unix.pipe ~cloexec:false () in
  let err_r, err_w = Unix.pipe ~cloexec:false () in
  let note_r, note_w = Unix.pipe ~cloexec:false () in
  if gone then Unix.close out_r;
  match Unix.fork () with
  | 0 -> (
      try
        Sys.set_signal Sys.sigpipe Sys.Signal_default;
        Option.iter (fun fd -> Unix.dup2 fd Unix.stdin) stdin;
        Unix.dup2 err_w Unix.stderr;
        if close_stdout then Unix.close Unix.stdout else Unix.dup2 out_w Unix.stdout;
        if not gone then Unix.close out_r;
        List.iter Unix.close [ err_r; out_w; err_w; note_r ];
        Unix._exit (body note_w)
      with exn ->
        prerr_endline (Printexc.to_string exn);
        Unix._exit 99)
  | pid ->
      Unix.close out_w;
      Unix.close err_w;
      Unix.close note_w;
      let stdout = if gone then "" else read_all out_r in
      let stderr = read_all err_r in
      let notes = read_all note_r in
      { stdout; stderr; notes; status = snd (Unix.waitpid [] pid) }

let expect name code o =
  if o.status <> Unix.WEXITED code then
    let status =
      match o.status with
      | Unix.WEXITED n -> "exit " ^ string_of_int n
      | WSIGNALED n -> "signal " ^ string_of_int n
      | WSTOPPED n -> "stop " ^ string_of_int n
    in
    fail "%s: expected exit %d, got %s with stdout %S and stderr %S" name code status
      o.stdout o.stderr

let refused =
  [
    [ "step"; "pairs"; "extra" ];
    [ "step"; "pairs"; "extra"; "--out=dest" ];
    [ "step"; "pairs"; "--label-file"; "-"; "extra"; "--out=dest" ];
    [ "step"; "pairs"; "--out=" ];
    [ "step"; "pairs"; "--label"; "\xff" ];
    [ "step"; "pairs"; "--label"; "--json" ];
    [ "step"; "pairs"; "--server=http://localhost" ];
  ]

let answered =
  [
    [ "step" ];
    [ "nope" ];
    [];
    [ "--help" ];
    [ "step"; "pairs"; "--help" ];
    [ "version" ];
    [ "--json"; "exit-codes" ];
  ]

(* An explicit destination on the bounded fill reader at a level that is not
   artifact-eligible. JSON may export data whatever level is selected. Text needs the
   eligible level, so each call here is a usage refusal. Invalid selections and values
   stay refused with JSON. *)
let refused_exports =
  [
    [ "step"; "fill"; "--size=1"; "--out=refused" ];
    [ "step"; "fill"; "--json=false"; "--size=1"; "--out=refused" ];
    [ "step"; "fill"; "--brief"; "--size=1"; "--out=refused" ];
    [ "step"; "fill"; "--size=1"; "--out=refused"; "--"; "--json" ];
    [ "step"; "fill"; "--json"; "--brief"; "--full"; "--out=refused" ];
    [ "step"; "fill"; "--json"; "--full=false"; "--out=refused" ];
    [ "step"; "fill"; "--json"; "--size=-1"; "--out=refused" ];
  ]

(* Invocations keep the default rule, so the runtime's JSON rule stays private. *)
let private_rule directory () =
  (match read_invocation (spill_cli directory) [ "step"; "fill"; "--out=refused" ] with
  | exception Contract_error m when contains m "saves JSON data" -> ()
  | _ -> fail "read invocation accepted a default destination");
  0

(* Without [sink] the call omits [on_spill]. A sink receives the notes pipe. *)
let accept ?stdin ?close_stdout ?gone ?sink c argv =
  child ?stdin ?close_stdout ?gone (fun notes ->
      let on_spill = Option.map (fun f -> f notes) sink in
      main ?on_spill ~argv c)

let record notes s = send notes (show s)

(* The ordinary runner's inline bytes at a budget nothing here exceeds, measured in a
   child so that the parent runs no library code before forking. *)
let measure directory argv =
  let o =
    child (fun _ ->
        let r = run (spill_cli ~max_bytes:1_048_576 directory) argv in
        send Unix.stdout (string_of_int (String.length (r.stdout ^ r.stderr)));
        0)
  in
  expect ("measure " ^ String.concat " " argv) 0 o;
  int_of_string o.stdout

let () =
  let directory = Filename.temp_dir "main-" "" in
  let c = cli directory in
  let input = Filename.concat directory "input" in
  Out_channel.with_open_bin input (fun out -> output_string out "from-stdin");
  let stdin = Unix.openfile input [ Unix.O_RDONLY ] 0 in
  Fun.protect
    ~finally:(fun () ->
      Unix.close stdin;
      Array.iter
        (fun name -> Sys.remove (Filename.concat directory name))
        (Sys.readdir directory);
      Unix.rmdir directory)
    (fun () ->
      (* Fork every child before the parent runs the library. *)
      expect "private rule" 0 (child (fun _ -> private_rule directory ()));
      let same cli argv =
        let o = accept cli argv in
        fun code ->
          let name = String.concat " " argv in
          let r = run cli argv in
          Option.iter
            (fun code -> if r.exit_code <> code then fail "%s: exit %d" name r.exit_code)
            code;
          expect name r.exit_code o;
          if o.stdout <> r.stdout || o.stderr <> r.stderr then
            fail "%s: streams %S %S differ from the ordinary runner" name o.stdout
              o.stderr
      in
      let ended =
        List.map (fun argv -> (same c argv, None)) (refused @ answered)
        @ List.map (fun argv -> (same (spill_cli directory) argv, Some 2)) refused_exports
      in
      let small = "\"\u{e9}x\"\n" in
      let large = "\"\u{e9}" ^ String.make 9000 'x' ^ "\"\n" in
      let exported =
        (* name, argv with one [--out], exact saved bytes or [None] for text *)
        [
          ( "json after",
            [ "step"; "fill"; "--json"; "--size=1"; "--out=after.json" ],
            Some small );
          ( "json before",
            [ "--json"; "step"; "fill"; "--size=1"; "--out=before.json" ],
            Some small );
          ( "json true",
            [ "step"; "fill"; "--json=true"; "--size=1"; "--out=true.json" ],
            Some small );
          ( "json delimiter",
            [ "step"; "fill"; "--json"; "--size=1"; "--out=delimiter.json"; "--" ],
            Some small );
          ( "json brief",
            [ "step"; "fill"; "--json"; "--brief"; "--size=1"; "--out=brief.json" ],
            Some small );
          ( "json full",
            [ "step"; "fill"; "--json"; "--full"; "--size=1"; "--out=full.json" ],
            Some small );
          ( "json oversized",
            [ "step"; "fill"; "--json"; "--size=9000"; "--out=large.json" ],
            Some large );
          ("text full", [ "step"; "fill"; "--full"; "--size=1"; "--out=full.txt" ], None);
          ( "text full false",
            [ "step"; "fill"; "--json=false"; "--full"; "--size=1"; "--out=false.txt" ],
            None );
        ]
        |> List.map (fun (name, argv, bytes) ->
            (name, argv, accept ~sink:record (spill_cli directory) argv, bytes))
      in
      (* The test format override, with no format flag, decides the same rule. *)
      let override format out =
        child (fun _ ->
            let o =
              Testing.run ~host:Host.unix ~format (spill_cli directory)
                [ "step"; "fill"; "--size=1"; "--out=" ^ out ]
            in
            send Unix.stdout o.output.stdout;
            send Unix.stderr o.output.stderr;
            o.output.exit_code)
      in
      let json_override = override Json "override.json" in
      let text_override = override Text "override.txt" in
      let from_stdin =
        accept ~stdin c [ "step"; "pairs"; "--label-file"; "-"; "--json" ]
      in
      let read_bytes = Unix.lseek stdin 0 Unix.SEEK_CUR in
      let flag_like = [ "step"; "pairs"; "--label=--json" ] in
      let data = accept c flag_like in
      let failing = [ "step"; "pairs"; "--label=boom" ] in
      let failed = accept c failing in
      let undelivered = accept ~close_stdout:true c [ "step"; "pairs"; "--label=x" ] in
      let unread = accept ~gone:true c [ "step"; "pairs"; "--label=x" ] in
      let environment_global =
        child (fun _ ->
            Unix.putenv "PROBE_KEY" "from-env";
            main (keyed directory) ~argv:[ "step"; "key"; "--json" ])
      in
      let s = spill_cli directory in
      let budget = Limits.minimum_output in
      let line path level format n =
        Printf.sprintf "%s|%s|%s|%d|%d\n" path level format n budget
      in
      let fill args = [ "step"; "fill"; "--json" ] @ args in
      (* The JSON reply grows one byte per [--size] unit from this base. *)
      let edge = budget - measure directory (fill [ "--size=0" ]) in
      let size n = "--size=" ^ string_of_int n in
      let over argv = measure directory argv in
      let notified =
        (* name, cli, argv, expected notes, then text the streams must contain to
           show the case reached its premise *)
        [
          ("at budget", s, fill [ size edge ], "", "");
          ( "one over",
            s,
            fill [ size (edge + 1) ],
            line "step fill" "-" "json" (budget + 1),
            "stdout_budget_exceeded" );
          ( "text success",
            s,
            [ "step"; "fill"; "--size=9000" ],
            line "step fill" "-" "text" (over [ "step"; "fill"; "--size=9000" ]),
            "stdout_budget_exceeded" );
          ( "failure",
            s,
            fill [ "--kind=refuse"; "--size=9000" ],
            line "step fill" "-" "json" (over (fill [ "--kind=refuse"; "--size=9000" ])),
            "PROBE_FAILED" );
          ( "text diagnostics only",
            s,
            [ "step"; "fill"; "--kind=refuse"; "--size=3000" ],
            "",
            "diagnostics_exceeded" );
          ( "failed save",
            spill_cli input,
            fill [ "--size=9000" ],
            line "step fill" "-" "json" (over (fill [ "--size=9000" ])),
            "Artifact delivery failed" );
          ( "eligible level",
            s,
            fill [ "--full"; "--size=9000" ],
            "",
            "stdout_budget_exceeded" );
          ( "artifact default",
            s,
            [ "step"; "dump"; "--json"; "--size=9000" ],
            "",
            "stdout_budget_exceeded" );
          ( "ineligible level",
            s,
            [ "step"; "dump"; "--json"; "--brief"; "--size=9000" ],
            line "step dump" "brief" "json"
              (over [ "step"; "dump"; "--json"; "--brief"; "--size=9000" ]),
            "stdout_budget_exceeded" );
          ( "explicit",
            s,
            [ "step"; "dump"; "--json"; "--brief"; "--size=9000"; "--out=spill-dest" ],
            "",
            "explicit_out" );
          ( "binary declaration",
            s,
            [ "step"; "blob"; "--json"; "--size=9000" ],
            line "step blob" "-" "json" (over [ "step"; "blob"; "--json"; "--size=9000" ]),
            "stdout_budget_exceeded" );
          ( "binary body",
            s,
            [ "step"; "blob"; "--json"; "--kind=blob"; "--size=9000" ],
            "",
            "binary_request" );
          ( "twin",
            s,
            [ "step"; "check"; "--json"; "--value=a" ],
            line "step check" "-" "json" (over [ "step"; "check"; "--json"; "--value=a" ]),
            "stdout_budget_exceeded" );
        ]
        |> List.map (fun (name, cli, argv, notes, evidence) ->
            (name, argv, accept ~sink:record cli argv, notes, evidence))
      in
      let raising = fill [ size 9001 ] in
      let raised = accept ~sink:(fun _ _ -> failwith "sink") s raising in
      let artifacts () = Array.length (Sys.readdir directory) in
      let before = artifacts () in
      let stopped = accept ~sink:(fun _ _ -> Unix._exit 5) s (fill [ size 9002 ]) in
      let published = artifacts () - before in
      List.iter (fun (check, code) -> check code) ended;
      if Sys.file_exists (Filename.concat directory "refused") then
        fail "a refused export was written";
      let saved name out =
        let path = Filename.concat directory out in
        if not (Sys.file_exists path) then fail "%s: %s was not saved" name out;
        In_channel.with_open_bin path In_channel.input_all
      in
      let destination argv =
        let last = List.find (String.starts_with ~prefix:"--out=") argv in
        String.sub last 6 (String.length last - 6)
      in
      List.iter
        (fun (name, argv, o, bytes) ->
          expect name 0 o;
          if o.notes <> "" then fail "%s: unexpected spill %S" name o.notes;
          if not (contains o.stdout "explicit_out") then
            fail "%s: receipt %S" name o.stdout;
          let got = saved name (destination argv) in
          match bytes with
          | Some want ->
              if got <> want then fail "%s: saved %S, expected %S" name got want
          | None ->
              if not (contains got "x" && String.ends_with ~suffix:"\n" got) then
                fail "%s: saved text %S" name got)
        exported;
      expect "json override" 0 json_override;
      if saved "json override" "override.json" <> small then fail "json override bytes";
      expect "text override" 2 text_override;
      if not (contains (text_override.stdout ^ text_override.stderr) "saves JSON data")
      then fail "text override: %S" (text_override.stdout ^ text_override.stderr);
      if Sys.file_exists (Filename.concat directory "override.txt") then
        fail "text override saved";
      expect "stdin" 0 from_stdin;
      if read_bytes <> String.length "from-stdin" then fail "stdin offset %d" read_bytes;
      let envelope = Yojson.Basic.from_string from_stdin.stdout in
      if member "payload" envelope |> member "data" <> `String "from-stdin" then
        fail "stdin reply %S" from_stdin.stdout;
      (* An accepted command delivers exactly what the ordinary runner produces. *)
      List.iter
        (fun (name, argv, o, failure) ->
          let r = run c argv in
          if r.exit_code <> 0 <> failure then fail "%s: ordinary exit %d" name r.exit_code;
          expect name r.exit_code o;
          if o.stdout <> r.stdout || o.stderr <> r.stderr then
            fail "%s: streams %S %S differ from %S %S" name o.stdout o.stderr r.stdout
              r.stderr)
        [
          ("flag-like value", flag_like, data, false);
          ("handler failure", failing, failed, true);
        ];
      if not (contains data.stdout "--json") then fail "flag-like reply %S" data.stdout;
      expect "undelivered" 1 undelivered;
      expect "unread" 0 unread;
      expect "environment global" 0 environment_global;
      if
        member "payload" (Yojson.Basic.from_string environment_global.stdout)
        |> member "data" <> `Int 8
      then fail "environment global: %S" environment_global.stdout;
      List.iter
        (fun (name, argv, o, notes, evidence) ->
          (match o.status with
          | Unix.WEXITED 99 | WSIGNALED _ | WSTOPPED _ ->
              fail "%s: %s ended badly: %S" name (String.concat " " argv) o.stderr
          | WEXITED _ -> ());
          if o.notes <> notes then fail "%s: notes %S, expected %S" name o.notes notes;
          if not (contains (o.stdout ^ o.stderr) evidence) then
            fail "%s: streams %S lack %S" name (o.stdout ^ o.stderr) evidence;
          if name = "at budget" && String.length o.stdout <> budget then
            fail "at budget: %d inline bytes" (String.length o.stdout))
        notified;
      (* A raising sink leaves the ordinary reply and exit. *)
      let r = run s raising in
      expect "raising sink" r.exit_code raised;
      if raised.stdout <> r.stdout || raised.stderr <> r.stderr then
        fail "raising sink: streams %S %S differ from %S %S" raised.stdout raised.stderr
          r.stdout r.stderr;
      (* The sink runs after publication and before any byte is drained. *)
      expect "stopped sink" 5 stopped;
      if stopped.stdout ^ stopped.stderr <> "" || published <> 1 then
        fail "stopped sink: wrote %S after %d artifacts"
          (stopped.stdout ^ stopped.stderr)
          published)
