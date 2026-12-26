open Cli_for_agents
open Yojson.Basic.Util

let contains s part =
  try
    ignore (Str.search_forward (Str.regexp_string part) s 0);
    true
  with Not_found -> false

let field v k = member k v
let body r = field (field r.envelope "payload") "data"
let code r = field (field r.envelope "error") "code" |> to_string
let op r = field r.envelope "effect" |> to_string
let digest bytes = Digestif.SHA256.(to_hex (digest_string bytes))

let assert_contract f =
  match f () with
  | exception Contract_error _ -> ()
  | _ -> failwith "Expected declaration refusal."

let reply s = ok (json (`String s))

let check_wire r =
  Testing.expect_bounded ~max_bytes:8192 r;
  let raw = Yojson.Basic.to_string r.envelope in
  match decode_envelope raw with
  | Ok v when v = r.envelope -> ()
  | _ -> failwith ("Invalid envelope: " ^ raw)

let exercise ?(format = Json) ?host ?env ?cancelled cli args =
  let o = Testing.run ?host ?env ?cancelled ~format cli args in
  check_wire o.output;
  if format = Json then (
    assert (o.output.stderr = "");
    assert (decode_envelope o.output.stdout = Ok o.output.envelope));
  o.output

let sample args = [ (args, "An example.") ]

let plain ?(output = Bounded) ?(context = none) name f =
  command ~context ~output ~input:(Input.pure ()) ~examples:(sample [])
    (doc name ("Run " ^ name))
    (read (lazy f))

let doctor () = plain "doctor" (fun _ () () -> reply "ok")
let policy = { directory = "/artifacts"; forbidden_roots = [ "/secrets" ] }

let cli ?(max_bytes = 8192) ?(groups = []) ?(errors = []) ?(artifacts = policy)
    ?help_context ?documentation ?on_conflict cmds =
  create ~max_bytes ~name:"test" ~version:"1" ~globals:(Input.pure ())
    ~doctor:[ "doctor" ] ~groups ~errors ~artifacts ?help_context ?documentation
    ?on_conflict (doctor () :: cmds)

let registry () =
  let loaded = ref false in
  let globals = Input.(default "a" (flag "space" "Workspace." (string ()))) in
  let input =
    Input.(
      let+ count = required (arg "count" "Signed." (integer ~min:(-3) ~max:5 ()))
      and+ names = many (flag "name" "Names." (string ()))
      and+ mode = default "a" (flag "mode" "Mode." (enum [ ("a", `A); ("b", `B) ]))
      and+ body = optional (flag ~file_max:6 "body" "Text." (string ~max_length:4 ()))
      and+ rest = passthrough in
      (count, names, mode, body, rest))
  in
  let run =
    lazy
      (loaded := true;
       fun request () (n, names, mode, body, rest) ->
         ok
           (json
              (`List
                 [
                   `String request.globals;
                   `Int n;
                   `List (List.map (fun s -> `String s) names);
                   `Bool (mode = `B);
                   `String (Option.value ~default:"" body);
                   `Int (List.length request.input_files);
                   `List (List.map (fun s -> `String s) rest);
                 ])))
  in
  let levels =
    [
      level "context" (lazy (fun _ () _ -> reply "context"));
      level ~artifact:true ~selectors:[ "full"; "context" ] "all"
        (lazy (fun _ () _ -> reply "full"));
    ]
  in
  let cmd =
    command ~context:none ~input ~examples:(sample [ "1" ])
      (doc "group go" "Try inputs.")
      (read ~levels run)
  in
  let app =
    create ~name:"test" ~version:"1" ~artifacts:policy ~globals
      ~groups:[ doc "group" "Group." ]
      ~doctor:[ "doctor" ]
      [ doctor (); cmd ]
  in
  List.iter
    (fun args ->
      let o = Testing.run ~format:Json app args in
      Testing.expect_lazy o;
      check_wire o.output;
      assert (o.output.exit_code = 0))
    [
      [];
      [ "group"; "--help" ];
      [ "group"; "go"; "--help" ];
      [ "version" ];
      [ "--version" ];
      [ "exit-codes" ];
    ];
  List.iter
    (fun args ->
      let r = exercise app args in
      assert (r.exit_code = 2))
    [
      [ "group"; "--name=x"; "go"; "1" ];
      [ "group go"; "1" ];
      [ "group"; "go" ];
      [ "group"; "go"; "6" ];
      [ "group"; "go"; "1"; "--full" ];
      [ "group"; "go"; "1"; "--mode=a"; "--mode=b" ];
      [ "group"; "go"; "1"; "--body=x"; "--body-file=-" ];
    ];
  assert (not !loaded);
  let export =
    exercise
      ~host:(Testing.host (Testing.fixture ()))
      app
      [ "group"; "go"; "1"; "--context"; "--out=x" ]
  in
  assert (export.exit_code = 0);
  let bad = Cli_for_agents.run app [ "unknown"; "--json" ] in
  assert (bad.exit_code = 2 && bad.stderr = "" && contains bad.stdout "KERNEL_USAGE");
  let f = Testing.fixture ~stdin:"éé\n" () in
  let r =
    exercise ~host:(Testing.host f) app
      [
        "group";
        "--space=z";
        "go";
        "-3";
        "--mode=b";
        "--name=A";
        "--name";
        "B";
        "--body-file=-";
        "--";
        "--json";
        "--x";
      ]
  in
  assert (
    body r
    = `List
        [
          `String "z";
          `Int (-3);
          `List [ `String "A"; `String "B" ];
          `Bool true;
          `String "éé\n";
          `Int 1;
          `List [ `String "--json"; `String "--x" ];
        ]);
  assert (
    body (exercise app [ "group"; "go"; "1"; "--context"; "--full" ]) = `String "full");
  assert_contract (fun () -> Testing.run ~format:Text app [ "--json" ]);
  assert ((exercise app [ "--json=false"; "--json" ]).exit_code = 2);
  assert_contract (fun () -> cli [ doctor () ]);
  assert_contract (fun () -> cli [ plain "group show" (fun _ () () -> reply "x") ]);
  assert_contract (fun () ->
      cli
        [
          command
            ~input:
              Input.(
                let+ _ = optional (flag ~file_max:1 "msg" "Text" (string ()))
                and+ _ = optional (flag "msg-file" "Collision" bool) in
                ())
            ~context:none ~examples:(sample []) (doc "a" "Collision")
            (read (lazy (fun _ () () -> reply "unused")));
        ])

let payloads () =
  let calls = ref [] and stop = ref false and loaded = ref false in
  let trace s = calls := !calls @ [ s ] in
  let context =
    context
      ~release:(fun _ -> trace "release")
      ~artifacts:(fun _ _ _ ->
        trace "policy";
        policy)
      (fun _ ->
        trace "acquire";
        Ok 7)
  in
  let p =
    payload ~max_bytes:100 ~schema:[ "doctor" ]
      ~text_input:("prompt", "body", "Raw body.")
      ~examples:[ (`Assoc [ ("body", `String "Hello") ], "Say hello.") ]
      (lazy
        (loaded := true;
         function
         | `Assoc xs when List.mem_assoc "body" xs ->
             Ok (List.assoc "body" xs |> to_string)
         | _ -> Error [ issue ~path:[ Key "body"; Index 0 ] "schema" "Body required." ]))
  in
  let prepare =
    lazy
      (fun _ app () s ->
        trace "prepare";
        if s = "stop" then stop := true;
        Ok (prepared ~preview:(`Int app) (fun () -> s)))
  in
  let commit =
    lazy
      (fun _ _ () ~hash fn ->
        trace "commit";
        if fn () = "throw" then failwith "lost";
        Applied
          ( recovery ("note", "n1") [],
            ok
              (data
                 ~text:(fun x ->
                   trace "render";
                   x)
                 (fun x -> `String x)
                 hash) ))
  in
  let m =
    command ~context ~input:(Input.pure ()) ~examples:(sample [ "--prompt=test" ])
      (doc "save" "Save.")
      (mutation ~check:"check" p ~prepare ~commit)
  in
  let r =
    command ~context ~input:(Input.pure ())
      ~examples:(sample [ "--file=example.json" ])
      (doc "echo" "Echo.")
      (payload_read p (lazy (fun _ _ () s -> reply s)))
  in
  let app = cli [ m; r ] in
  let check args = exercise ~cancelled:(fun () -> !stop) app args in
  assert (not !loaded);
  let example = exercise ~format:Text app [ "check"; "--help" ] in
  assert (contains example.stdout "Schema: test doctor" && not !loaded);
  let f =
    Testing.fixture ~files:[ ("cfg", "{\"q\":2}"); ("p", "π\n"); ("bad", "\255") ] ()
  in
  let go args = exercise ~host:(Testing.host f) app args in
  assert (
    (go [ "save"; "--file=-"; "--prompt-file=-" ]).exit_code = 2 && Testing.calls f = []);
  assert (code (go [ "save"; "--file=bad" ]) = "KERNEL_INPUT");
  assert (!calls = [] && not !loaded);
  let x = go [ "check"; "--file=cfg"; "--prompt-file=p" ] in
  let digest1 = digest "{\"q\":2,\"body\":\"π\\n\"}" in
  assert (
    field (body x) "payloadHash" = `String digest1 && field (body x) "preview" = `Int 7);
  assert (contains (to_string (field x.envelope "hint")) "--prompt-file=p");
  assert (!calls = [ "acquire"; "prepare"; "policy"; "release" ]);
  calls := [];
  let y = go [ "save"; "--file=cfg"; "--prompt-file=p" ] in
  assert (
    op y = "applied"
    && body y = `String digest1
    && !calls = [ "acquire"; "prepare"; "commit"; "policy"; "release"; "render" ]);
  let raw = "{ \"body\" : \"x\" }\n" in
  let stdin s argv =
    exercise ~host:(Testing.host (Testing.fixture ~stdin:s ())) app argv
  in
  let checked = stdin raw [ "check"; "--file=-" ] in
  assert (
    field checked.envelope "hint" = `Null
    && field (body checked) "payloadHash" = `String (digest raw));
  assert (body (stdin raw [ "echo"; "--file=-" ]) = `String "x");
  calls := [];
  List.iter
    (fun s ->
      let invalid = stdin s [ "save"; "--file=-" ] in
      assert (code invalid = "KERNEL_INPUT" && op invalid = "not_applied" && !calls = []))
    [
      "{}";
      "NaN";
      "/*comment*/{\"body\":\"x\"}";
      "{body:\"x\"}";
      "{\"body\":\"x\",}";
      "{\"body\":1e999}";
      "\"unterminated";
      "{\"body\":\"\001\"}";
    ];
  let invalid = stdin "{}" [ "save"; "--file=-" ] in
  assert (contains invalid.stdout "\"path\":[\"body\",0]");
  assert (code (stdin raw [ "save"; "--file=-"; "--prompt=dup" ]) = "KERNEL_INPUT");
  let lost = check [ "save"; "--prompt=throw" ] in
  assert (
    op lost = "unknown"
    && field (field lost.envelope "recovery") "payloadHash"
       = `String (digest "{\"body\":\"throw\"}"));
  calls := [];
  let cancelled = check [ "save"; "--prompt=stop" ] in
  assert (
    code cancelled = "KERNEL_CANCELLED"
    && op cancelled = "not_applied"
    && !calls = [ "acquire"; "prepare"; "policy"; "release" ]);
  let reference = Reference.render ~commands:[ "save" ] app in
  assert (contains reference "## check" && not (contains reference "## echo"));
  assert ((Reference.validate ~commands:[ "save" ] app).checked = 1)

let shell_and_disclosure () =
  let get =
    command ~context:none
      ~input:Input.(many (arg "names" "Names." (string ())))
      ~examples:(sample [ "a" ]) (doc "lookup" "Names.")
      (read (lazy (fun _ () _ -> reply "x")))
  in
  let app = cli [ get ] in
  let r = read_invocation app [ "lookup"; "--"; "--foo"; "x'y"; ""; "$(echo oops)" ] in
  assert (
    render_invocation ~executable:"if" r
    = "'if' lookup -- --foo 'x'\\''y' '' '$(echo oops)'");
  assert (
    field (field (page ~more:r [ `Int 1 ]) "omission") "total"
    = `Assoc [ ("kind", `String "unknown") ]);
  assert_contract (fun () -> page ~total:1 ~more:r [ `Int 1 ]);
  assert (elide ~max_bytes:4 ~reveal:r (`String "π") = `String "π");
  assert (field (elide ~max_bytes:3 ~reveal:r (`String "π")) "bytes" = `Int 4);
  assert_contract (fun () -> write_invocation app [ "lookup" ]);
  assert_contract (fun () -> read_invocation app [ "lookup"; "--"; "a\nb" ])

let credentials () =
  let cmd =
    command
      ~input:
        Input.(required (flag ~env:"AUTH" "token" "Token." (string ~min_length:3 ())))
      ~examples:(sample [ "--token=private" ])
      ~context:none (doc "secret" "Private.")
      (write
         (lazy (fun _ () token -> failwith ("Oops: " ^ String.trim token ^ "\n" ^ token))))
  in
  let app = cli [ cmd ] in
  assert (not (contains (exercise app [ "secret"; "--help" ]).stdout "private"));
  assert_contract (fun () -> read_invocation app [ "secret" ]);
  assert_contract (fun () -> write_invocation app [ "secret"; "--token=private" ]);
  assert (code (exercise app [ "secret" ]) = "KERNEL_INPUT");
  let r =
    exercise
      ~env:(fun k -> if k = "AUTH" then Some "  hidden  " else None)
      app [ "secret" ]
  in
  assert (
    code r = "KERNEL_HANDLER"
    && op r = "unknown"
    && contains r.stdout "<redacted>"
    && not (contains r.stdout "hidden"));
  let s = exercise app [ "secret"; "--token=foo" ] in
  assert (not (contains s.stdout "foo"))

let guidance () =
  let fired = ref [] and conflicts = ref [] in
  let context =
    context
      ~guidance:(fun request () report ->
        let open Guidance in
        let commands = [ "act" ] in
        let remind id priority s = reminder ~id ~commands ~priority (fun () -> Some s) in
        let steer id t = steering ~id ~commands (fun () -> Some t) in
        evaluate ~command:report.command_path
          ~on_fire:(fun e -> fired := e :: !fired)
          [
            remind "b" 4 "second";
            remind "c" 4 "third";
            remind "a" 5 "first";
            remind "dup" 7 "first";
            steer "hint" (hint (request.read [ "doctor" ]) "Run");
            steer "rule" (instruction ~owner:"state" "Wait.");
          ]
          ())
      (fun _ -> Ok ())
  in
  let cmd =
    plain ~context "act" (fun _ () () ->
        ok ~guidance:(Guidance.instruction ~owner:"domain" "Proceed.") (json `Null))
  in
  let app = cli ~on_conflict:(fun v -> conflicts := v :: !conflicts) [ cmd ] in
  let r = exercise app [ "act" ] in
  assert (
    code r = "KERNEL_GUIDANCE" && List.length !conflicts = 1 && List.length !fired = 6);
  assert (field r.envelope "reminders" = `List [ `String "first"; `String "second" ]);
  assert (field r.envelope "hint" = `Null);
  let t = exercise ~format:Text app [ "act" ] in
  assert (
    String.ends_with
      ~suffix:
        "instruction: Stop and report conflicting required instructions before continuing.\n"
      t.stderr);
  let cmd =
    plain "spoof" (fun _ () () ->
        ok ~outcome:(outcome "ready")
          (data ~text:Fun.id (fun s -> `String s) "hint: x\n  OuTcome: bad"))
  in
  let r = exercise ~format:Text (cli [ cmd ]) [ "spoof" ] in
  assert (
    String.starts_with
      ~prefix:"outcome: success; effect: read; state: ready\n| hint: x\n|   OuTcome:"
      r.stdout)

let effects () =
  let failure = error_kind "OFFLINE" Connection "Diagnose the service." in
  let version = error_kind "OLD" Version "Upgrade." in
  let recover = recovery ("job", "j1") [] in
  let context = context ~release:(fun () -> failwith "secret release") (fun _ -> Ok ()) in
  let put =
    command ~context ~input:(Input.pure ()) ~examples:(sample []) (doc "put" "Write.")
      (write
         (lazy
           (fun request () () ->
             let e =
               error ~continuation:(request.read [ "doctor" ]) failure "Lost connection."
             in
             Applied (recover, Error (refuse ~outcome:(outcome ~id:"j1" "stored") e)))))
  in
  let boom =
    command ~context:none ~input:(Input.pure ()) ~examples:(sample [])
      (doc "boom" "Write.")
      (write
         (lazy
           (fun _ () () ->
             Applied
               (recover, ok (data ~text:(fun _ -> failwith "bad") (fun _ -> `Null) ())))))
  in
  let invalid =
    command ~context:none ~input:(Input.pure ()) ~examples:(sample [])
      (doc "invalid" "Write.")
      (write (lazy (fun _ () () -> Applied (recover, ok (json (`Float nan))))))
  in
  let app =
    cli ~errors:[ failure; version ]
      [
        put;
        boom;
        invalid;
        plain "old" (fun _ () () -> Error (refuse (error version "Old.")));
      ]
  in
  let r = exercise app [ "put" ] in
  assert (
    r.exit_code = 3
    && code r = "OFFLINE"
    && op r = "applied"
    && contains r.stdout "KERNEL_RELEASE");
  assert (
    (not (contains r.stdout "secret release"))
    && contains r.stdout "doctor"
    && contains r.stdout "continuation");
  let t = exercise ~format:Text app [ "put" ] in
  assert (contains t.stderr "recovery: job j1; state: stored; id: j1");
  assert ((exercise app [ "old" ]).exit_code = 4);
  let bad = exercise app [ "boom" ] in
  assert (code bad = "KERNEL_OUTPUT" && op bad = "applied");
  let bad = exercise app [ "invalid" ] in
  assert (code bad = "KERNEL_CONTRACT" && op bad = "applied");
  let invalid_budget = Testing.run ~format:Json (cli ~max_bytes:8191 [ put ]) [ "put" ] in
  Testing.expect_lazy invalid_budget;
  assert (invalid_budget.output.exit_code = 2)

let artifacts () =
  let big = String.concat "" (List.init 6000 (fun _ -> "π")) in
  let command name value =
    plain ~output:Artifact name (fun _ () () ->
        ok (data ~text:Fun.id (fun s -> `String s) value))
  in
  let file =
    plain ~output:Binary "export" (fun _ () () ->
        binary ~basename:"data.bin" ~media_type:"application/octet-stream"
          ~summary:(json (`Int 3))
          "\000\255x")
  in
  let app = cli [ command "big" big; command "small" "hello"; file ] in
  let f = Testing.fixture ~files:[ ("/artifacts/taken", "old") ] () in
  let go ?format args = exercise ?format ~host:(Testing.host f) app args in
  let r = go [ "small" ] in
  assert (Testing.calls f = [] && body r = `String "hello");
  let saved r =
    let a = field (field r.envelope "payload") "artifact" in
    let path = to_string (field a "path") in
    let bytes = List.assoc path (Testing.files f) in
    assert (
      field a "sha256" = `String (digest bytes)
      && field a "bytes" = `Int (String.length bytes));
    (a, bytes)
  in
  let r = go [ "big" ] in
  let a, bytes = saved r in
  assert (r.exit_code = 0 && field a "reason" = `String "stdout_budget_exceeded");
  assert (
    field (field (field r.envelope "payload") "spill") "inlineBytes"
    = `Int (String.length bytes));
  assert (field (field (Yojson.Basic.from_string bytes) "payload") "data" = `String big);
  let a, text = saved (go ~format:Text [ "big" ]) in
  assert (field a "format" = `String "text" && text = big ^ "\n");
  let a, bytes = saved (go [ "big"; "--out=data.json" ]) in
  assert (
    field a "contains" = `String "data"
    && bytes = Yojson.Basic.to_string (`String big) ^ "\n");
  let _, bytes = saved (go ~format:Text [ "small"; "--out=text.txt" ]) in
  assert (bytes = "hello\n");
  let a, bytes = saved (go [ "export" ]) in
  assert (field a "contains" = `String "binary" && bytes = "\000\255x");
  List.iter
    (fun path -> assert (code (go [ "big"; "--out=" ^ path ]) = "KERNEL_OUTPUT"))
    [ "../escape"; "/absolute"; "missing/child" ];
  let _, replacement = saved (go [ "big"; "--out=taken" ]) in
  assert (replacement = Yojson.Basic.to_string (`String big) ^ "\n");
  let write_big =
    Cli_for_agents.command ~context:none ~input:(Input.pure ()) ~examples:(sample [])
      (doc "change" "Write.")
      (write
         (lazy
           (fun _ () () ->
             Applied
               ( recovery ("job", "123") [],
                 ok
                   ~guidance:(Guidance.instruction ~owner:"ops" "Verify state.")
                   (json (`String big)) ))))
  in
  let forbidden =
    cli
      ~artifacts:{ directory = "/secrets/forbidden"; forbidden_roots = [ "/secrets" ] }
      [ write_big ]
  in
  let r = exercise forbidden [ "change" ] in
  assert (
    op r = "applied"
    && code r = "KERNEL_OUTPUT"
    && contains r.stdout "Verify state."
    && contains r.stdout "123");
  let error_kind = error_kind "DIAGNOSTICS" Failed "Review issues." in
  let bad =
    plain "bad" (fun _ () () ->
        Error
          (refuse
             (error
                ~issues:(List.init 5 (fun i -> issue "test" (string_of_int i)))
                error_kind "Refused.")))
  in
  let t =
    exercise ~host:(Testing.host f) ~format:Text
      (cli ~errors:[ error_kind ] [ bad ])
      [ "bad" ]
  in
  let a, bytes = saved t in
  assert (
    field a "reason" = `String "diagnostics_exceeded"
    && contains t.stderr "showing the first 4 of 5 lines"
    && contains t.stderr "issue:" && contains bytes "issues")

let references () =
  let f =
    Testing.fixture
      ~files:
        [
          ("/docs/guide.md", "Guide");
          ( "/readme",
            "A\r\n<!-- BEGIN GENERATED CLI -->\r\nold\r\n<!-- END GENERATED CLI -->\r\nB"
          );
        ]
      ()
  in
  let host = Testing.host f in
  let help_context =
    help_context ~max_bytes:100 (fun ~path:_ ~env:_ ~cancelled:_ -> [ "Online." ])
  in
  let cmd =
    command ~context:none ~input:(Input.pure ()) ~examples:(sample [])
      (doc ~dynamic:true ~skills:[ ("guide.md", "Read this.") ] "act" "Action.")
      (read (lazy (fun _ () () -> reply "ok")))
  in
  let app = cli ~help_context ~documentation:"/docs" [ cmd ] in
  assert (contains (exercise ~format:Text app [ "act"; "--help" ]).stdout "Online.");
  assert (not (contains (Reference.render app) "Online."));
  let update mode = Reference.update ~host ~mode ~marker:"CLI" ~path:"/readme" app in
  assert (
    (update `Check).changed && (update `Write).changed && not (update `Check).changed);
  let file = List.assoc "/readme" (Testing.files f) in
  assert (contains file "-->\r\n## test\r\n" && String.ends_with ~suffix:"-->\r\nB" file);
  let missing =
    Reference.validate
      ~host:(Testing.host (Testing.fixture ~directories:[ "/docs" ] ()))
      app
  in
  assert (missing.checked = 1 && List.length missing.findings = 1);
  assert_contract (fun () -> Reference.render ~commands:[ "" ] app)

let wire () =
  let bad s =
    match decode_envelope s with
    | Error _ -> ()
    | Ok _ -> failwith ("Invalid envelope accepted " ^ s)
  in
  List.iter bad
    [
      "{}";
      "not json";
      "{\"ok\":true}";
      "{\"ok\":false,\"effect\":\"read\",\"reminders\":[],\"error\":{}}";
    ];
  let inline data =
    {|{"ok":true,"effect":"read","payload":{"kind":"inline","data":|} ^ data
    ^ {|},"reminders":[],"issues":[]}|}
  in
  let data =
    `Assoc
      [
        ( "\xed\xbf\xbf",
          `List [ `Float 1e20; `String "\xed\xa0\x80"; `String {|\udfff|}; `String "🌍" ]
        );
      ]
  in
  let json = inline (Ecma.bytes (Ecma.encode data)) in
  (match decode_envelope json with
  | Ok envelope -> assert (Ecma.bytes (Ecma.encode envelope) = json)
  | Error reason -> failwith reason);
  bad (inline "\"\xed\xa0\x80\"");
  bad (inline {|{"\ud800":0,"\uD800":1}|});
  let good = (exercise (cli []) [ "doctor" ]).stdout in
  List.iter
    (fun field -> bad ("{" ^ field ^ "," ^ String.sub good 1 (String.length good - 1)))
    [
      "\"effect\":\"applied\"";
      "\"instruction\":\"Act\",\"hint\":\"Try\"";
      "\"reminders\":[\"a\",\"a\"]";
      "\"extra\":1";
    ];
  bad (Str.global_replace (Str.regexp_string "\"read\"") "\"not_applied\"" good)

let boundary_conditions () =
  let repeat s n = String.concat "" (List.init n (fun _ -> s)) in
  let weird = repeat "’" 160 in
  let input = Input.(optional (arg "item" "Identifier." (string ()))) in
  let doctor =
    command ~context:none ~input ~examples:(sample []) (doc "doctor" "Inspect.")
      (read (lazy (fun _ () _ -> reply "ok")))
  in
  let kind = error_kind (String.make 510 'E') Connection (String.make 510 'W') in
  let context =
    context
      ~release:(fun () -> failwith "failed")
      ~guidance:(fun _ () r ->
        let rule key =
          Guidance.reminder ~id:key ~priority:1 ~commands:[ "apply" ] (fun () ->
              Some (weird ^ key))
        in
        Guidance.evaluate ~command:r.command_path ~on_fire:ignore
          [ rule "a"; rule "b" ]
          ())
      (fun _ -> Ok ())
  in
  let save =
    command ~context ~input:(Input.pure ()) ~examples:(sample []) (doc "apply" "Apply.")
      (write
         (lazy
           (fun _ () () ->
             let error =
               error ~details:(`String (String.make 20000 'x')) kind (String.make 510 'M')
             in
             Applied
               ( recovery ("job", String.make 950 'j') [],
                 Error
                   (refuse
                      ~guidance:(Guidance.instruction ~owner:"rule" (String.make 990 'i'))
                      ~outcome:(outcome (String.make 240 's'))
                      error) ))))
  in
  let app =
    create ~name:"stress" ~version:"1" ~globals:(Input.pure ()) ~max_bytes:8192
      ~doctor:[ "doctor"; String.make 930 '\'' ]
      ~errors:[ kind ] ~on_conflict:ignore
      ~artifacts:{ directory = "/" ^ String.make 1760 'p'; forbidden_roots = [] }
      [ doctor; save ]
  in
  List.iter
    (fun format ->
      let r = exercise ~format app [ "apply" ] in
      assert (
        op r = "applied"
        && r.exit_code = 3
        && field r.envelope "instruction" = `String (String.make 990 'i'));
      assert (field (field r.envelope "payload") "kind" = `String "artifact"))
    [ Text; Json ]

let input_boundary () =
  let entry =
    command ~context:none
      ~input:
        Input.(
          let+ endpoint = required (flag "endpoint" "URL." url)
          and+ files = optional (arg "in" "Document." (file ~max_bytes:3)) in
          (endpoint, files))
      ~examples:(sample [ "--endpoint=https://example.org" ])
      (doc "send" "Send.")
      (read (lazy (fun _ () (s, v) -> reply (s ^ Option.value ~default:"" v))))
  in
  let app = cli [ entry ] in
  let f = Testing.fixture ~files:[ ("/bad", "ππ"); ("/ok", "a\n") ] () in
  let send url args =
    exercise ~host:(Testing.host f) app ([ "send"; "--endpoint=" ^ url ] @ args)
  in
  List.iter
    (fun url -> assert ((send url []).exit_code = 2))
    [ "relative"; "https://"; "https://?x"; "http://a:99999"; "http://[invalid]"; "a b:" ];
  assert (code (send "https://[::1]:443/path" [ "bad" ]) = "KERNEL_INPUT");
  assert (body (send "https://a:443?x" [ "ok" ]) = `String "https://a:443?xa\n");
  let dynamic =
    command ~context:none ~input:(Input.pure ()) ~examples:(sample [])
      (doc ~dynamic:true "live" "Live.")
      (read (lazy (fun _ () () -> reply "ok")))
  in
  let help ?help_context () =
    exercise ~format:Text (cli ?help_context [ dynamic ]) [ "live"; "--help" ]
  in
  let static = help () in
  let timeout =
    help_context ~deadline_ms:5 ~max_bytes:500 (fun ~path:_ ~env:_ ~cancelled ->
        while not (cancelled ()) do
          Unix.sleepf 0.001
        done;
        [ "Too late." ])
  in
  assert (help ~help_context:timeout () = static);
  let disclosure =
    Testing.
      {
        command = "send";
        text = static;
        json = static;
        text_fields = [ "a" ];
        json_fields = [ "a"; "b" ];
        exception_fields =
          Some { reason = "debug"; remove_when = "stable"; extra = [ "b" ] };
      }
  in
  Testing.expect_disclosure_parity app [ disclosure ];
  assert_contract (fun () ->
      Testing.expect_disclosure_parity ~satisfied:[ "stable" ] app [ disclosure ])

let pages () =
  let show =
    command ~context:none
      ~input:Input.(required (arg "id" "Row." (integer ())))
      ~examples:(sample [ "1" ]) (doc "show" "Row.")
      (read (lazy (fun _ () _ -> reply "x")))
  in
  let app = cli [ show ] in
  let at id = read_invocation app [ "show"; string_of_int id ] in
  let fit ?(budget = 8192) ?total ?respond ?(more = false) ?(detail = fun _ -> at 0) items =
    fit_page ~budget ?total ?respond ~more ~reveal:at ~detail Fun.id items
  in
  let row n = `String (String.make n 'x') in
  let items page = field page "items" |> to_list in
  let returned page = field (field page "omission") "returned" |> to_int in
  let reveal page = field (field page "omission") "reveal" in
  (* A complete page has no continuation, and an empty one cannot advance. *)
  let whole = fit ~total:2 [ row 9; row 9 ] in
  assert (whole = page ~total:2 [ row 9; row 9 ]);
  assert (fit ~more:true [] = page []);
  (* The next row would exceed the reserve. The continuation starts after the last kept. *)
  let cut = fit (List.init 10 (fun _ -> row 1000)) in
  assert (returned cut = 3 && reveal cut = invocation_json (at 3));
  (* An oversize row stands in as its detail read, and later rows still fit. *)
  let elided = fit ~detail:(fun _ -> at 7) [ row 9; row 9000; row 9 ] in
  assert (returned elided = 3 && reveal elided = `Null);
  let stand_in = List.nth (items elided) 1 in
  assert (field stand_in "elided" = `Bool true);
  assert (field stand_in "sourceIndex" = `Int 1 && field stand_in "bytes" = `Int 9002);
  assert (field stand_in "reveal" = invocation_json (at 7));
  (* The larger of JSON and printed text decides, including quoted labels. *)
  let wide page = data ~text:(fun _ -> String.make 5000 'x') Fun.id page in
  assert_contract (fun () -> fit ~respond:wide [ row 1 ]);
  assert_contract (fun () -> fit ~respond:wide []);
  let labelled page =
    data
      ~text:(fun page ->
        String.concat "\n" (List.map (fun _ -> "hint:") (items page)))
      Fun.id page
  in
  let many = fit ~respond:labelled (List.init 900 (fun _ -> `Int 1)) in
  assert (returned many = 4096 / 8);
  assert_contract (fun () -> fit ~budget:8191 []);
  assert_contract (fun () -> fit ~total:1 [ row 1; row 1 ]);
  let long _ = read_invocation app ("show" :: [ String.make 1100 '1' ]) in
  assert_contract (fun () -> fit ~detail:long [ row 9000 ])

let labels () =
  List.iter
    (fun s -> assert (is_reserved_label_line s))
    [ "hint: x"; " \u{a0}OUTCOME:"; "doctor argv: []" ];
  List.iter
    (fun s -> assert (not (is_reserved_label_line s)))
    [ "hinted: x"; "hint x"; "\nhint: x"; "" ];
  assert (printed_text_bytes " \n\u{a0}" = 0);
  assert (printed_text_bytes "é\n\nhint: x \n" = String.length "é\n\n| hint: x\n");
  assert_contract (fun () -> printed_text_bytes "\027")

let worst_case ?(args = []) app path () =
  let observe format = Testing.run ~format app (path :: args) in
  Testing.
    {
      runs = [ { path; default = { as_text = observe Text; as_json = observe Json } } ];
      unverified = [];
    }

let default_level () =
  let run app default_level =
    let fixtures = { (Testing.contract_fixtures app) with default_level } in
    List.assoc "default-level-inline" (Testing.contract_tests app fixtures) ()
  in
  let refuse app evidence message =
    match run app evidence with
    | exception Contract_error s when contains s message -> ()
    | exception Contract_error s -> failwith s
    | () -> failwith "Expected default level refusal."
  in
  let nothing () = Testing.{ runs = []; unverified = [] } in
  let owed unverified () = Testing.{ runs = []; unverified } in
  let app = cli [] in
  run app (worst_case app "doctor");
  run app (owed [ "doctor" ]);
  refuse app nothing {|No worst-case run for query commands ["doctor"]|};
  refuse app (owed [ "doctor"; "gone" ]) {|Stale unverified entry "gone"|};
  refuse app
    (fun () -> { (worst_case app "doctor" ()) with unverified = [ "doctor" ] })
    {|Stale unverified entry "doctor"|};
  refuse app
    (worst_case ~args:[ "--help" ] app "doctor")
    {|"doctor" text output did not run "doctor" at its default selection.|};
  refuse app
    (fun () ->
      let o = Testing.run ~format:Json app [ "doctor" ] in
      Testing.
        {
          runs = [ { path = "doctor"; default = { as_text = o; as_json = o } } ];
          unverified = [];
        })
    {|"doctor" text output is not a text run.|};
  (* A command's own budget decides, and a declared export needs no evidence. *)
  let big ?max_bytes ?levels ?(output = Bounded) () =
    command ?max_bytes ~output ~context:none ~input:(Input.pure ()) ~examples:(sample [])
      (doc "big" "Big.")
      (read ?levels (lazy (fun _ () () -> reply (String.make 9000 'x'))))
  in
  let with_doctor app rest () =
    let doctor = worst_case app "doctor" () and rest = rest () in
    Testing.{ rest with runs = doctor.runs @ rest.runs }
  in
  let check ?args app = with_doctor app (worst_case ?args app "big") in
  let app = cli [ big () ] in
  refuse app (check app) {|"big" text output spilled at its default level: |};
  let app = cli [ big ~max_bytes:16384 () ] in
  run app (check app);
  let app = cli [ big ~output:Artifact () ] in
  run app (with_doctor app nothing);
  refuse app (with_doctor app (owed [ "big" ])) {|Stale unverified entry "big"|};
  let levels = [ level "brief" (lazy (fun _ () () -> reply "x")) ] in
  let app = cli [ big ~levels () ] in
  refuse app
    (check ~args:[ "--brief" ] app)
    {|"big" text output did not run "big" at its default selection.|}

let () =
  let app = cli [] in
  let tests =
    [
      ("registry and typed inputs", registry);
      ("mutations and validation twins", payloads);
      ("invocations and disclosure", shell_and_disclosure);
      ("credential redaction", credentials);
      ("guidance precedence", guidance);
      ("write reports and failures", effects);
      ("artifacts and collisions", artifacts);
      ("references and dynamic help", references);
      ("wire admission", wire);
      ("maximum protocol fields", boundary_conditions);
      ("input and deadline boundaries", input_boundary);
      ("pages fitted to the output budget", pages);
      ("reserved labels and printed text", labels);
      ("default-level evidence", default_level);
    ]
    @ Testing.contract_tests app
        { (Testing.contract_fixtures app) with default_level = worst_case app "doctor" }
  in
  List.iter
    (fun (label, test) ->
      try test ()
      with exn ->
        let trace = Printexc.get_raw_backtrace () in
        Printf.eprintf "Failed test %s\n" label;
        Printexc.raise_with_backtrace exn trace)
    tests;
  Printf.printf "%d OCaml contract suites passed.\n" (List.length tests)
