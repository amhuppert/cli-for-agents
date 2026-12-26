(* Inline replies and saved diagnostics through the library's public read path. Expected
   bytes and limits follow "Inline bytes and printed detail" in the native engine design.
   Literal JSON responses were recorded from the TypeScript version of the library, which
   the repository no longer has. *)

open Cli_for_agents

let fail fmt = Printf.ksprintf failwith fmt
let show (r : run_result) = String.escaped (r.stdout ^ r.stderr)
let member = Yojson.Basic.Util.member
let keys = function `Assoc fields -> List.map fst fields | _ -> []
let compact = Yojson.Basic.to_string ~std:true
let sample_usage = error_kind "SAMPLE_USAGE" Usage "The request needs work."

let cc_usage =
  error_kind "CC_USAGE" Usage "The request needs corrected input or identity."

let artifacts = { directory = "/artifacts"; forbidden_roots = [] }

(* "sample" returns [!reply ()]. Its guidance evaluates [!rules] with [!sink] as the
   firing sink. "load" reads a payload that its decoder always refuses. *)
let reply = ref (fun () -> ok (json `Null))
let rules : unit Guidance.rule list ref = ref []
let sink : (json -> unit) ref = ref ignore

let probe =
  let unit = Input.pure () in
  let sample =
    command
      ~context:
        (context
           ~guidance:(fun _ () _ ->
             Guidance.evaluate ~command:"sample" ~on_fire:!sink !rules ())
           (fun _ -> Ok ()))
      ~input:unit
      ~examples:[ ([], "Run the sample.") ]
      (doc "sample" "Run the sample.")
      (read (lazy (fun _ () () -> !reply ())))
  in
  let refusing =
    payload ~max_bytes:1024
      ~examples:[ (`Assoc [], "An object.") ]
      (lazy
        (fun (_ : json) : (unit, issue list) result ->
          Error [ issue "schema" "Name required." ]))
  in
  let load =
    command ~context:none ~input:unit
      ~examples:[ ([ "--file=/in.json" ], "Load a payload.") ]
      (doc "load" "Load a payload.")
      (payload_read refusing (lazy (fun _ () () () -> ok (json `Null))))
  in
  let export =
    command ~context:none ~input:unit ~output:Artifact
      ~examples:[ ([], "Export the sample.") ]
      (doc "export" "Export the sample.")
      (read (lazy (fun _ () () -> !reply ())))
  in
  create ~name:"probe" ~version:"1" ~globals:unit ~errors:[ sample_usage; cc_usage ]
    ~doctor:[ "sample" ] ~artifacts ~on_conflict:ignore [ sample; load; export ]

let invoke ?(files = []) args =
  let f = Testing.fixture ~files () in
  (run ~host:(Testing.host f) probe args, f)

let refusal ?details ?data () =
  Error (refuse ?data (error ?details sample_usage "Request failed."))

(* The whole stream, its decoded envelope and no file. *)
let expect_json name args ~exit expected =
  let r, f = invoke args in
  if r.exit_code <> exit || r.stderr <> "" || r.stdout <> expected ^ "\n" then
    fail "%s: exit %d: %s" name r.exit_code (show r);
  if compact r.envelope <> expected then fail "%s: envelope" name;
  if Testing.files f <> [] then fail "%s: wrote a file" name

let expect_text name args ~exit expected =
  let r, f = invoke args in
  if
    r.exit_code <> exit || r.stdout <> ""
    || r.stderr <> String.concat "\n" expected ^ "\n"
  then fail "%s: exit %d: %s" name r.exit_code (show r);
  if Testing.files f <> [] then fail "%s: wrote a file" name

let conflict =
  {|{"instructions":[{"instruction":{"ownerId":"one","text":"First."},"provenance":{"kind":"handler","ownerId":"one"}},{"instruction":{"ownerId":"two","text":"Second."},"provenance":{"kind":"rule","ruleId":"rule","commandPath":"sample"}}]}|}

let stop = "Stop and report conflicting required instructions before continuing."

let conflicted =
  {|{"code":"KERNEL_GUIDANCE","message":"Required instructions conflict."}|}

(* A handler instruction and one competing rule. Domain details stay in place, before
   the conflict. Without them the details follow the error's constructed fields. A
   conflict after success constructs a kernel error with details after its message. *)
let conflicts () =
  let first = Guidance.instruction ~owner:"one" "First." in
  rules :=
    [
      Guidance.steering ~id:"rule" ~commands:[ "sample" ] (fun () ->
          Some (Guidance.instruction ~owner:"two" "Second."));
    ];
  let refused ?details () =
    Error (refuse ~guidance:first (error ?details sample_usage "Invalid."))
  in
  let head =
    {|{"ok":false,"effect":"read","reminders":[],"instruction":"|} ^ stop ^ {|",|}
  in
  let with_detail =
    head
    ^ {|"error":{"message":"Invalid.","details":{"domain":{"reason":"Details."},"conflict":|}
    ^ conflict
    ^ {|},"why":"The request needs work.","code":"SAMPLE_USAGE","exitClass":"usage","issues":[],"secondary":[|}
    ^ conflicted ^ "]}}"
  in
  (reply := fun () -> refused ~details:(`Assoc [ ("reason", `String "Details.") ]) ());
  expect_json "conflict with details" [ "--json"; "sample" ] ~exit:2 with_detail;
  expect_text "conflict with details as text" [ "sample" ] ~exit:2
    [
      "error: SAMPLE_USAGE: Invalid.";
      "why: The request needs work.";
      {|details: {"domain":{"reason":"Details."},"conflict":|} ^ conflict ^ "}";
      "secondary: KERNEL_GUIDANCE: Required instructions conflict.";
      "outcome: failed; exit: usage; code: SAMPLE_USAGE; effect: read";
      "instruction: " ^ stop;
    ];
  let r, _ = invoke [ "sample" ] in
  if compact r.envelope <> with_detail then
    fail "conflict text envelope: %s" (compact r.envelope);
  (reply := fun () -> refused ());
  expect_json "conflict without details" [ "--json"; "sample" ] ~exit:2
    (head
   ^ {|"error":{"message":"Invalid.","why":"The request needs work.","code":"SAMPLE_USAGE","exitClass":"usage","details":{"conflict":|}
   ^ conflict ^ {|},"issues":[],"secondary":[|} ^ conflicted ^ "]}}");
  (reply := fun () -> ok ~guidance:first (json (`String "ok")));
  expect_json "conflict after success" [ "--json"; "sample" ] ~exit:1
    ({|{"ok":false,"effect":"read","payload":{"kind":"inline","data":"ok"},"reminders":[],"instruction":"|}
   ^ stop
   ^ {|","error":{"message":"Required instructions conflict.","details":{"conflict":|}
   ^ conflict
   ^ {|},"code":"KERNEL_GUIDANCE","exitClass":"failed","why":"Required guidance conflicted or could not be collected.","issues":[],"secondary":[]}}|}
    );
  rules := []

(* Original error issues keep their slot after the message and guidance issues extend
   them. Issues supplied only by guidance follow the constructed fields. *)
let issue_slots () =
  let cases n = List.init n (fun i -> issue "warning" (Printf.sprintf "case %d" i)) in
  let listed n =
    String.concat ","
      (List.init n (fun i -> Printf.sprintf {|{"code":"warning","message":"case %d"}|} i))
  in
  (reply :=
     fun () ->
       Error
         (refuse
            (error ~issues:(cases 4)
               ~details:(`Assoc [ ("reason", `String "Visible.") ])
               sample_usage "Request failed.")));
  expect_json "domain issues and details" [ "--json"; "sample" ] ~exit:2
    ({|{"ok":false,"effect":"read","reminders":[],"error":{"message":"Request failed.","issues":[|}
   ^ listed 4
   ^ {|],"details":{"reason":"Visible."},"why":"The request needs work.","code":"SAMPLE_USAGE","exitClass":"usage","secondary":[]}}|}
    );
  rules :=
    [
      Guidance.reminder ~id:"remind" ~commands:[ "sample" ] ~priority:1 (fun () ->
          Some "Remember.");
    ];
  (sink := fun _ -> failwith "sink");
  let added =
    {|{"code":"KERNEL_GUIDANCE","message":"Guidance firing sink failed.","path":["guidance","firingSink"]}|}
  in
  let head =
    {|{"ok":false,"effect":"read","reminders":["Remember."],"error":{"message":"Request failed.",|}
  in
  let rest =
    {|"why":"The request needs work.","code":"SAMPLE_USAGE","exitClass":"usage",|}
  in
  (reply :=
     fun () -> Error (refuse (error ~issues:(cases 1) sample_usage "Request failed.")));
  expect_json "guidance issue after own issues" [ "--json"; "sample" ] ~exit:2
    (head ^ {|"issues":[|} ^ listed 1 ^ "," ^ added ^ "]," ^ rest ^ {|"secondary":[]}}|});
  (reply := fun () -> refusal ());
  expect_json "guidance issue alone" [ "--json"; "sample" ] ~exit:2
    (head ^ rest ^ {|"issues":[|} ^ added ^ {|],"secondary":[]}}|});
  rules := [];
  sink := ignore

(* Direct kernel errors put the catalog explanation after the class and an explicit
   reason after the message. *)
let kernel_order () =
  let order name args code expected =
    let r, _ = invoke ~files:[ ("/in.json", "{}") ] args in
    let error = member "error" (Yojson.Basic.from_string r.stdout) in
    if
      r.exit_code <> 2
      || member "code" error <> `String code
      || keys error <> expected
      || r.stdout <> compact r.envelope ^ "\n"
    then fail "%s: %s" name (show r)
  in
  let default = [ "message"; "issues"; "code"; "exitClass"; "why"; "secondary" ] in
  order "usage" [ "--json"; "sample"; "--bogus" ] "KERNEL_USAGE" default;
  order "schema" [ "--json"; "load"; "--file=/in.json" ] "KERNEL_INPUT" default;
  order "file"
    [ "--json"; "load"; "--file=/missing.json" ]
    "KERNEL_INPUT"
    [ "message"; "why"; "code"; "exitClass"; "issues"; "secondary" ]

(* A text failure beyond the printed limits saves its complete JSON envelope, which is
   the inline JSON response. *)
let saved name args =
  let json, _ = invoke ("--json" :: args) in
  let r, f = invoke args in
  let reason = member "reason" (member "artifact" (member "payload" r.envelope)) in
  match Testing.files f with
  | [ (_, content) ]
    when content = json.stdout && json.exit_code = 2 && r.exit_code = 2 && r.stdout = ""
         && reason = `String "diagnostics_exceeded" ->
      ()
  | files -> fail "%s: %d files: %s" name (List.length files) (show r)

let head = [ "error: SAMPLE_USAGE: Request failed."; "why: The request needs work." ]
let verdict = "outcome: failed; exit: usage; code: SAMPLE_USAGE; effect: read"

(* Body bytes are UTF-8 including each LF. A details line of 2,048 bytes fits. *)
let body_bytes () =
  let detail n =
    `Assoc
      [
        ( "reason",
          `String
            (String.concat "" (List.init (n / 2) (fun _ -> "\xc3\xa9"))
            ^ String.make (n mod 2) 'x') );
      ]
  in
  List.iter
    (fun total ->
      let details = detail (total - 23) in
      let printed = "details: " ^ compact details in
      assert (String.length printed + 1 = total);
      (reply := fun () -> refusal ~details ());
      let name = Printf.sprintf "%d-byte body" total in
      if total <= 2048 then
        expect_text name [ "sample" ] ~exit:2 (head @ [ printed; verdict ])
      else saved name [ "sample" ])
    [ 2047; 2048; 2049 ]

(* Blank primary lines count. Four body lines fit and a fifth needs storage. *)
let body_lines () =
  let lines text =
    reply := fun () -> refusal ~data:(data ~text:(fun () -> text) (fun () -> `Null) ()) ()
  in
  lines "one\n\nthree\nfour";
  expect_text "four lines" [ "sample" ] ~exit:2
    (head @ [ "one"; ""; "three"; "four"; verdict ]);
  lines "one\n\nthree\nfour\nfive";
  saved "five lines" [ "sample" ];
  (* Failure issues are body lines. Four fit and a details line makes a fifth. *)
  let cases n = List.init n (fun i -> issue "warning" (Printf.sprintf "case %d" i)) in
  let printed n = List.init n (Printf.sprintf "issue: warning: case %d") in
  (reply :=
     fun () -> Error (refuse (error ~issues:(cases 4) sample_usage "Request failed.")));
  expect_text "four issues" [ "sample" ] ~exit:2 (head @ printed 4 @ [ verdict ]);
  (reply :=
     fun () ->
       Error
         (refuse
            (error ~issues:(cases 4)
               ~details:(`Assoc [ ("reason", `String "Small.") ])
               sample_usage "Request failed.")));
  saved "four issues and details" [ "sample" ];
  (* Success issues stay in the trail, with no limit of their own. A text reply equal to
     the budget stays inline. One more byte saves the whole joined text. *)
  let trail = String.concat "" (List.map (fun s -> s ^ "\n") (printed 5)) in
  List.iter
    (fun extra ->
      let primary =
        String.make (Limits.default_output - 1 - String.length trail + extra) 'x'
      in
      let expected = primary ^ "\n" ^ trail in
      (reply :=
         fun () ->
           ok ~issues:(cases 5) (data ~text:(fun () -> primary) (fun () -> `Null) ()));
      let r, f = invoke [ "sample" ] in
      let reason () = member "reason" (member "artifact" (member "payload" r.envelope)) in
      match (extra, Testing.files f) with
      | 0, [] when r.exit_code = 0 && r.stdout = expected && r.stderr = "" ->
          assert (String.length expected = Limits.default_output)
      | 1, [ (_, content) ]
        when r.exit_code = 0 && content = expected
             && reason () = `String "stdout_budget_exceeded" ->
          ()
      | _ -> fail "text %d byte over the budget: %s" extra (show r))
    [ 0; 1 ];
  reply := fun () -> ok (json `Null)

(* Secondary failures count separately from the body. A hint naming another CLI's
   command fails arbitration once per rule. *)
let secondary_count () =
  let found = ref None in
  let elsewhere =
    command ~context:none ~input:(Input.pure ())
      ~examples:[ ([], "Look elsewhere.") ]
      (doc "elsewhere" "Look elsewhere.")
      (read
         (lazy
           (fun request () () ->
             found := Some (request.read [ "elsewhere" ]);
             ok (json `Null))))
  in
  let other =
    create ~name:"other" ~version:"1" ~globals:(Input.pure ()) ~doctor:[ "elsewhere" ]
      ~artifacts [ elsewhere ]
  in
  ignore (run ~host:(Testing.host (Testing.fixture ())) other [ "elsewhere" ]);
  let stale = match !found with Some r -> r | None -> fail "no invocation" in
  let stale_hints n =
    List.init n (fun i ->
        Guidance.steering ~id:(Printf.sprintf "stale-%d" i) ~commands:[ "sample" ]
          (fun () -> Some (Guidance.hint stale "Look elsewhere")))
  in
  let details = `Assoc [ ("reason", `String "Small.") ] in
  (reply := fun () -> refusal ~details ());
  rules := stale_hints 4;
  expect_text "four secondaries" [ "sample" ] ~exit:2
    (head
    @ [ "details: " ^ compact details ]
    @ List.init 4 (fun _ ->
        "secondary: KERNEL_CONTRACT: Hint references an invalid invocation.")
    @ [ verdict ]);
  rules := stale_hints 5;
  saved "five secondaries" [ "sample" ];
  rules := []

(* Each active reminder must fit alone as [{"ruleId":id,"text":text}] within 1,024
   bytes. Evidence does not count, and every
   rule here carries it. One that does not fit prevents collection of the whole batch:
   the successful payload stays, with no reminder and no firing. Reminders that fit
   alone but not together still fire and then fail selection. Sizes below are counted
   by hand from the literal JSON. *)
let reminder_sizes () =
  let fired = ref [] in
  (sink := fun e -> fired := Yojson.Basic.Util.(to_string (member "ruleId" e)) :: !fired);
  (reply := fun () -> ok (json (`String "kept")));
  (* Texts whose JSON string body takes exactly [n] bytes. A quote encodes as two
     bytes and the emoji as four UTF-8 bytes. *)
  let ascii n = String.make n 'a' in
  let quoted n = "\"" ^ ascii (n - 6) ^ "\xf0\x9f\x99\x82" in
  let single id encoded =
    String.length {|[{"ruleId":"","text":""}]|} + String.length id + encoded
  in
  let remind ?(priority = 1) id text =
    Guidance.reminder ~evidence:"The payload file is outside .cc." ~id
      ~commands:[ "sample" ] ~priority (fun () -> text)
  in
  let expect name ~exit ?code ~reminders ~fired:expected () =
    fired := [];
    let r, _ = invoke [ "--json"; "sample" ] in
    let e = r.envelope in
    let payload = member "data" (member "payload" e) in
    let error_code =
      match member "error" e with `Assoc _ as error -> member "code" error | _ -> `Null
    in
    let shown = Yojson.Basic.Util.(to_list (member "reminders" e)) in
    if
      r.exit_code <> exit
      || payload <> `String "kept"
      || (error_code <> match code with Some c -> `String c | None -> `Null)
      || shown <> List.map (fun s -> `String s) reminders
      || List.rev !fired <> expected
      || r.stdout <> compact e ^ "\n"
    then
      fail "%s: exit %d, fired [%s]: %s" name r.exit_code
        (String.concat "," (List.rev !fired))
        (show r)
  in
  List.iter
    (fun (label, text) ->
      let id = "remind" in
      let fits = text (1024 - single id 0) and over = text (1025 - single id 0) in
      rules := [ remind id (Some fits) ];
      expect (label ^ " at 1,024 bytes") ~exit:0 ~reminders:[ fits ] ~fired:[ id ] ();
      rules := [ remind id (Some over) ];
      expect (label ^ " at 1,025 bytes") ~exit:1 ~code:"KERNEL_GUIDANCE" ~reminders:[]
        ~fired:[] ();
      rules := [ remind "a-short" (Some "Short."); remind id (Some over) ];
      expect
        (label ^ " after a valid reminder")
        ~exit:1 ~code:"KERNEL_GUIDANCE" ~reminders:[] ~fired:[] ();
      rules :=
        [
          remind ~priority:3 "a-first" (Some "First.");
          remind ~priority:2 "b-second" (Some "Second.");
          remind ~priority:1 id (Some over);
        ];
      expect
        (label ^ " below the selection cutoff")
        ~exit:1 ~code:"KERNEL_GUIDANCE" ~reminders:[] ~fired:[] ())
    [ ("ASCII", ascii); ("quote and emoji", quoted) ];
  (* Two single arrays of 560 bytes join into 1,119. *)
  let half id = ascii (560 - single id 0) in
  let a = half "a-half" and b = String.map (fun _ -> 'b') (half "b-half") in
  let both = {|[{"ruleId":"a-half","text":""},{"ruleId":"b-half","text":""}]|} in
  assert (String.length both + String.length a + String.length b = 1119);
  rules := [ remind "a-half" (Some a); remind "b-half" (Some b) ];
  expect "combined overflow" ~exit:1 ~code:"KERNEL_CONTRACT" ~reminders:[]
    ~fired:[ "a-half"; "b-half" ] ();
  rules := [ remind "a-half" (Some a); remind "b-half" (Some a) ];
  expect "deduplicated text" ~exit:0 ~reminders:[ a ] ~fired:[ "a-half"; "b-half" ] ();
  rules := [ remind "a-short" (Some "Short."); remind "b-inactive" None ];
  expect "inactive rule" ~exit:0 ~reminders:[ "Short." ] ~fired:[ "a-short" ] ();
  rules := [];
  sink := ignore;
  reply := fun () -> ok (json `Null)

(* [Ecma.refuse] keeps the details-first domain error. The expected envelope is
   the recorded TypeScript reply to [logs trace --since=x<DEL>y]. Its 356 bytes, including
   the final LF, have SHA-256
   0640c6344afbe96a567436921e8bcfdcee76f8c0daac2a21d188d04f7ef9bb25, and with [???] in
   place of the input, 69b03565ac1c96725fb8e3f6258b85f1ee1cbc04808418398677f8d8f6fa7eaf. *)
let del = "\x7f"

let timestamp input =
  error
    ~details:(`Assoc [ ("input", `String input) ])
    ~issues:
      [
        issue ~path:[ Key "flags"; Key "since" ] "invalid_timestamp"
          "Expected an ISO timestamp.";
      ]
    cc_usage "Invalid --since timestamp. Supply an ISO timestamp."

let paired_error input =
  {|{"ok":false,"effect":"read","reminders":[],"error":{"message":"Invalid --since timestamp. Supply an ISO timestamp.","details":{"input":"|}
  ^ input
  ^ {|"},"issues":[{"code":"invalid_timestamp","path":["flags","since"],"message":"Expected an ISO timestamp."}],"why":"The request needs corrected input or identity.","code":"CC_USAGE","exitClass":"usage","secondary":[]}}|}

let expect_raw name (r : run_result) ~exit ~stdout ~stderr =
  if r.exit_code <> exit || r.stdout <> stdout || r.stderr <> stderr then
    fail "%s: exit %d: %s" name r.exit_code (show r)

let paired () =
  let invalid = "x" ^ del ^ "y" in
  (reply := fun () -> Error (Ecma.refuse (timestamp invalid)));
  let expected = paired_error invalid ^ "\n" in
  assert (String.length expected = 356);
  let r, f = invoke [ "--json"; "sample" ] in
  expect_raw "paired inline" r ~exit:2 ~stdout:expected ~stderr:"";
  if Testing.files f <> [] then fail "paired inline: wrote a file";
  (reply := fun () -> Error (Ecma.refuse (timestamp "???")));
  let r, _ = invoke [ "--json"; "sample" ] in
  expect_raw "paired question marks" r ~exit:2
    ~stdout:(paired_error "???" ^ "\n")
    ~stderr:"";
  (* Text keeps DEL in the details line. *)
  (reply := fun () -> Error (Ecma.refuse (timestamp invalid)));
  let r, _ = invoke [ "sample" ] in
  expect_raw "paired text" r ~exit:2 ~stdout:""
    ~stderr:
      (String.concat "\n"
         [
           "error: CC_USAGE: Invalid --since timestamp. Supply an ISO timestamp.";
           "why: The request needs corrected input or identity.";
           {|issue: invalid_timestamp: Expected an ISO timestamp. (["flags","since"])|};
           {|details: {"input":"x|} ^ del ^ {|y"}|};
           "outcome: failed; exit: usage; code: CC_USAGE; effect: read";
           "";
         ]);
  (* An explicit export saves the same bytes. The compact receipt lists the issue with
     its path before its message. *)
  let f = Testing.fixture () in
  let r = run ~host:(Testing.host f) probe [ "--json"; "export"; "--out=since.json" ] in
  (match Testing.files f with
  | [ ("/artifacts/since.json", content) ] when content = expected -> ()
  | _ -> fail "paired export: %s" (show r));
  expect_raw "paired receipt" r ~exit:2 ~stderr:""
    ~stdout:
      ({|{"ok":false,"effect":"read","reminders":[],"error":{"message":"Invalid --since timestamp. Supply an ISO timestamp.","why":"The request needs corrected input or identity.","code":"CC_USAGE","exitClass":"usage","secondary":[],"issues":[{"code":"invalid_timestamp","path":["flags","since"],"message":"Expected an ISO timestamp."}]},"payload":{"kind":"artifact","artifact":{"path":"/artifacts/since.json","format":"json","mediaType":"application/json","bytes":356,"sha256":"0640c6344afbe96a567436921e8bcfdcee76f8c0daac2a21d188d04f7ef9bb25","reason":"explicit_out","contains":"response"},"summary":{"omitted":true}}}|}
     ^ "\n");
  (* Without its own issues the error keeps the trailing issues slot. Guidance issues
     keep their ordinary member order after the handler's own. *)
  let pathless = issue "note" "No path." in
  (reply :=
     fun () ->
       Error
         (Ecma.refuse
            (error ~details:(`Assoc [ ("input", `String del) ]) cc_usage "Bad input.")));
  let tail =
    {|"why":"The request needs corrected input or identity.","code":"CC_USAGE","exitClass":"usage",|}
  in
  let r, _ = invoke [ "--json"; "sample" ] in
  expect_raw "paired without issues" r ~exit:2 ~stderr:""
    ~stdout:
      ({|{"ok":false,"effect":"read","reminders":[],"error":{"message":"Bad input.","details":{"input":"|}
     ^ del ^ {|"},|} ^ tail ^ {|"issues":[],"secondary":[]}}|} ^ "\n");
  rules :=
    [
      Guidance.reminder ~id:"remind" ~commands:[ "sample" ] ~priority:1 (fun () ->
          Some "Remember.");
    ];
  (sink := fun _ -> failwith "sink");
  (reply :=
     fun () ->
       Error
         (Ecma.refuse
            (error
               ~issues:[ pathless; issue ~path:[ Index 0 ] "at" "Here." ]
               ~details:(`Float 0.1) cc_usage "Bad input.")));
  let r, _ = invoke [ "--json"; "sample" ] in
  expect_raw "paired with guidance issue" r ~exit:2 ~stderr:""
    ~stdout:
      ({|{"ok":false,"effect":"read","reminders":["Remember."],"error":{"message":"Bad input.","details":0.1,"issues":[{"code":"note","message":"No path."},{"code":"at","path":[0],"message":"Here."},{"code":"KERNEL_GUIDANCE","message":"Guidance firing sink failed.","path":["guidance","firingSink"]}],|}
     ^ tail ^ {|"secondary":[]}}|} ^ "\n");
  rules := [];
  sink := ignore;
  (* The ordinary constructor keeps its order and escapes DEL. *)
  (reply := fun () -> Error (refuse (timestamp invalid)));
  let r, _ = invoke [ "--json"; "sample" ] in
  expect_raw "ordinary order" r ~exit:2 ~stderr:""
    ~stdout:
      ({|{"ok":false,"effect":"read","reminders":[],"error":{"message":"Invalid --since timestamp. Supply an ISO timestamp.","issues":[{"code":"invalid_timestamp","message":"Expected an ISO timestamp.","path":["flags","since"]}],"details":{"input":"x\u007fy"},"why":"The request needs corrected input or identity.","code":"CC_USAGE","exitClass":"usage","secondary":[]}}|}
     ^ "\n");
  reply := fun () -> ok (json `Null)

let () =
  conflicts ();
  issue_slots ();
  paired ();
  kernel_order ();
  body_bytes ();
  body_lines ();
  secondary_count ();
  reminder_sizes ()
