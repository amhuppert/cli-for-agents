open Cli_for_agents
open Yojson.Basic.Util

let lone = "\xed\xa0\x80" (* U+D800 as a WTF-8 triple *)
let del = "\x7f"

let contains s sub =
  let n = String.length sub in
  let rec at i = i + n <= String.length s && (String.sub s i n = sub || at (i + 1)) in
  at 0

let expect_bytes value expected =
  let got = Ecma.bytes (Ecma.encode value) in
  if got <> expected then failwith (Printf.sprintf "Expected %S, got %S" expected got)

let expect_refused value =
  match Ecma.encode value with
  | exception Contract_error _ -> ()
  | t -> failwith ("Accepted invalid value: " ^ String.escaped (Ecma.bytes t))

(* Expected bytes are JSON.stringify results for the same JavaScript values. *)
let scalars () =
  List.iter
    (fun (value, expected) -> expect_bytes value expected)
    [
      (`Null, "null");
      (`Bool true, "true");
      (`Bool false, "false");
      (`Int 0, "0");
      (`Int (-1), "-1");
      (`Int 9007199254740991, "9007199254740991");
      (`Int (-9007199254740991), "-9007199254740991");
      (`Float 0., "0");
      (`Float (-0.), "0");
      (`Float 2., "2");
      (`Float (-1.5), "-1.5");
      (`Float 0.1, "0.1");
      (`Float 1e-6, "0.000001");
      (`Float 1e-7, "1e-7");
      (`Float 1e20, "100000000000000000000");
      (`Float 1e21, "1e+21");
      (`Float 5e-324, "5e-324");
      (`Float max_float, "1.7976931348623157e+308");
      (`String "\"\\/\b\012\n\r\t", {|"\"\\/\b\f\n\r\t"|});
      (`String "\x00\x01\x0b\x1f\x7f", {|"\u0000\u0001\u000b\u001f|} ^ del ^ {|"|});
      (* C1 controls and the line and paragraph separators stay literal. *)
      ( `String "\xc2\x80\xc2\x85\xc2\x9f\xe2\x80\xa8\xe2\x80\xa9",
        "\"\xc2\x80\xc2\x85\xc2\x9f\xe2\x80\xa8\xe2\x80\xa9\"" );
      (`String "\xed\x9f\xbf\xee\x80\x80", "\"\xed\x9f\xbf\xee\x80\x80\"");
      (`String "\xf0\x9f\x98\x80\xf4\x8f\xbf\xbf", "\"\xf0\x9f\x98\x80\xf4\x8f\xbf\xbf\"");
      (`String lone, {|"\ud800"|});
      (`String "a\xed\xaf\xbfb", {|"a\udbffb"|});
      (`String "\xed\xbf\xbf", {|"\udfff"|});
      (* A low unit before a high one and two high units are both isolated. *)
      (`String "\xed\xb0\x80\xed\xa0\x80", {|"\udc00\ud800"|});
      (`String (lone ^ lone), {|"\ud800\ud800"|});
      (`String (lone ^ "\xe2\x80\xa8"), {|"\ud800|} ^ "\xe2\x80\xa8\"");
    ]

let keys () =
  (* Supplied member order is kept, including integer-like names. *)
  expect_bytes
    (`Assoc
       [
         ("b", `Int 1);
         ("a", `List []);
         ("10", `Assoc []);
         ("2", `Null);
         (lone, `Bool true);
         ("\n" ^ del, `String "");
       ])
    ({|{"b":1,"a":[],"10":{},"2":null,"\ud800":true,"\n|} ^ del ^ {|":""}|});
  expect_bytes
    (`List [ `Int 1; `List [ `Float 2.5 ]; `Assoc [ ("x", `Null) ] ])
    {|[1,[2.5],{"x":null}]|};
  expect_bytes
    (`Assoc [ ("a", `Null); ("\xed\xb0\x80", `Null) ])
    {|{"a":null,"\udc00":null}|}

let invalid () =
  let strings =
    [
      lone ^ "\xed\xb0\x80" (* a surrogate pair spelled as two triples *);
      "\xed\xa0";
      "\xed";
      "\xf0\x9f\x98";
      "a\xc3";
      "\x80";
      "\xff";
      "\xc0\xaf";
      "\xc1\xbf";
      "\xe0\x80\xaf";
      "\xe0\x9f\xbf";
      "\xf0\x8f\xbf\xbf";
      "\xf4\x90\x80\x80";
      "\xf5\x80\x80\x80";
      "\xed\xa0\x41";
      "\xe2\x28\xa1";
    ]
  in
  List.iter
    (fun s ->
      expect_refused (`String s);
      expect_refused (`Assoc [ (s, `Null) ]);
      expect_refused (`List [ `Int 1; `Assoc [ ("k", `List [ `String s ]) ] ]))
    strings;
  List.iter expect_refused
    [
      `Assoc [ ("a", `Null); ("a", `Int 1) ];
      `List [ `Assoc [ ("x", `Null); ("y", `Null); ("x", `Null) ] ];
      `Assoc [ (lone, `Null); (lone, `Null) ];
      `Int 9007199254740992;
      `Int (-9007199254740992);
      `Int min_int;
      `Int max_int;
      `Assoc [ ("n", `Int min_int) ];
      `Float nan;
      `Float infinity;
      `Float neg_infinity;
      `List [ `Float 1.; `Float neg_infinity ];
    ]

let current = ref ("", Ecma.encode `Null)
let plain = ref `Null
let tree = ref `Null
let artifacts = { directory = "/artifacts"; forbidden_roots = [] }

let probe max_bytes =
  let unit = Input.pure () in
  let show =
    command ~context:none ~input:unit ~output:Artifact
      ~examples:[ ([], "Show the value.") ]
      (doc "value show" "Show a checked value.")
      (read
         (lazy
           (fun _ () () ->
             let text, t = !current in
             ok (Ecma.data ~text t))))
  in
  let save =
    command ~context:none ~input:unit ~output:Binary
      ~examples:[ ([], "Save bytes.") ]
      (doc "value save" "Save bytes with a checked summary.")
      (read
         (lazy
           (fun _ () () ->
             let text, t = !current in
             binary ~basename:"value.bin" ~media_type:"application/octet-stream"
               ~summary:(Ecma.data ~text t) "bytes")))
  in
  let structured =
    command ~context:none ~input:unit ~output:Artifact
      ~examples:[ ([], "Show the tree.") ]
      (doc "value tree" "Show a checked tree.")
      (read (lazy (fun _ () () -> ok (Ecma.structural !tree))))
  in
  let dump =
    command ~context:none ~input:unit ~output:Binary
      ~examples:[ ([], "Dump bytes.") ]
      (doc "value dump" "Dump bytes with a checked tree summary.")
      (read
         (lazy
           (fun _ () () ->
             binary ~basename:"tree.bin" ~media_type:"application/octet-stream"
               ~summary:(Ecma.structural !tree) "tree bytes")))
  in
  let ordinary =
    command ~context:none ~input:unit
      ~examples:[ ([], "Show ordinary data.") ]
      (doc "plain show" "Show ordinary data.")
      (read (lazy (fun _ () () -> ok (json !plain))))
  in
  create ~name:"probe" ~version:"1" ~globals:unit ~on_conflict:ignore
    ~groups:[ doc "value" "Checked values."; doc "plain" "Ordinary values." ]
    ~doctor:[ "plain"; "show" ] ~artifacts ~max_bytes
    [ show; save; structured; dump; ordinary ]

let large = probe 65536
let small = probe Limits.minimum_output
let invoke ?(cli = large) fixture args = run ~host:(Testing.host fixture) cli args

let inline_envelope data =
  {|{"ok":true,"effect":"read","payload":{"kind":"inline","data":|} ^ data
  ^ {|},"reminders":[],"issues":[]}|} ^ "\n"

let delivered (r : run_result) =
  if not (String.is_valid_utf_8 r.stdout && String.is_valid_utf_8 r.stderr) then
    failwith "Raw WTF-8 reached a stream."

let only_file fixture =
  match Testing.files fixture with
  | [ (path, content) ] ->
      if not (String.is_valid_utf_8 content) then failwith "Raw WTF-8 reached a file.";
      (path, content)
  | files -> failwith (Printf.sprintf "Expected one file, found %d." (List.length files))

let artifact (r : run_result) = r.envelope |> member "payload" |> member "artifact"

let delivery () =
  let marker = lone ^ del ^ "/\xc2\x85\xe2\x80\xa8" in
  let row i =
    `Assoc [ ("id", `Int (i + 1)); ("left", `String ("a" ^ lone)); ("score", `Float 0.1) ]
  in
  let value = `Assoc [ ("ref", `String marker); ("rows", `List (List.init 300 row)) ] in
  let t = Ecma.encode value and text = "Checked value \xc3\xa9 with 300 rows" in
  let bytes = Ecma.bytes t in
  assert (contains bytes ({|{"ref":"\ud800|} ^ del ^ "/\xc2\x85\xe2\x80\xa8\""));
  assert (contains bytes {|{"id":300,"left":"a\ud800","score":0.1}]}|});
  assert (String.length bytes > Limits.minimum_output);
  current := (text, t);
  (* Inline JSON: the envelope carries exactly the checked bytes. The structured
     envelope keeps the internal WTF-8 representation. *)
  let inline = invoke (Testing.fixture ()) [ "--json"; "value"; "show" ] in
  delivered inline;
  assert (inline.exit_code = 0 && inline.stderr = "");
  assert (inline.stdout = inline_envelope bytes);
  assert (inline.envelope |> member "payload" |> member "data" = value);
  (* Text keeps the ordinary text path. *)
  let as_text = invoke (Testing.fixture ()) [ "value"; "show" ] in
  assert (as_text.exit_code = 0 && as_text.stdout = text ^ "\n" && as_text.stderr = "");
  (* Explicit JSON and text exports, each in a fresh isolated host. *)
  let f = Testing.fixture () in
  let saved = invoke f [ "--json"; "value"; "show"; "--out=value.json" ] in
  delivered saved;
  assert (saved.exit_code = 0);
  assert (only_file f = ("/artifacts/value.json", bytes ^ "\n"));
  assert (artifact saved |> member "reason" = `String "explicit_out");
  assert (artifact saved |> member "contains" = `String "data");
  let f = Testing.fixture () in
  let saved = invoke f [ "value"; "show"; "--out=value.txt" ] in
  delivered saved;
  assert (saved.exit_code = 0);
  assert (only_file f = ("/artifacts/value.txt", text ^ "\n"));
  (* The minimum budget spills the same envelope that the larger budget printed. *)
  let f = Testing.fixture () in
  let spilled = invoke ~cli:small f [ "--json"; "value"; "show" ] in
  delivered spilled;
  assert (spilled.exit_code = 0);
  assert (String.length spilled.stdout <= Limits.minimum_output);
  let _, content = only_file f in
  assert (content = inline.stdout);
  let manifest = artifact spilled in
  assert (manifest |> member "reason" = `String "stdout_budget_exceeded");
  assert (manifest |> member "bytes" = `Int (String.length content));
  let spill = spilled.envelope |> member "payload" |> member "spill" in
  assert (spill |> member "inlineBytes" = `Int (String.length inline.stdout));
  assert (spill |> member "maxBytes" = `Int Limits.minimum_output);
  (* A binary receipt retains the checked summary and writes it with the same encoder. *)
  let summary = `Assoc [ ("ref", `String marker) ] in
  current := ("Summary", Ecma.encode summary);
  let f = Testing.fixture () in
  let receipt = invoke f [ "--json"; "value"; "save" ] in
  delivered receipt;
  assert (receipt.exit_code = 0);
  let path, content = only_file f in
  assert (content = "bytes" && String.ends_with ~suffix:"-value.bin" path);
  assert (contains receipt.stdout ({|"summary":|} ^ Ecma.bytes (Ecma.encode summary)))

let ordinary () =
  let f = Testing.fixture () in
  let refused value =
    plain := value;
    let r = invoke f [ "--json"; "plain"; "show" ] in
    delivered r;
    assert (r.exit_code = 1);
    assert (r.envelope |> member "error" |> member "code" = `String "KERNEL_CONTRACT")
  in
  refused (`String lone);
  refused (`Assoc [ ("k", `List [ `String "\xc3" ]) ]);
  refused (`Assoc [ ("a", `Null); ("a", `Null) ]);
  refused (`Float nan);
  (* Ordinary data keep their existing writer, including float spelling and escapes. *)
  let value =
    `Assoc [ ("s", `String (del ^ "/")); ("f", `Float 1e20); ("g", `Float 2.) ]
  in
  plain := value;
  let r = invoke f [ "--json"; "plain"; "show" ] in
  assert (r.exit_code = 0);
  let expected = Yojson.Basic.to_string ~std:true value in
  assert (r.stdout = inline_envelope expected);
  assert (expected <> Ecma.bytes (Ecma.encode value));
  assert (Testing.files f = [])

let failed (r : run_result) =
  let error = r.envelope |> member "error" in
  if
    r.exit_code <> 1
    || error |> member "code" <> `String "KERNEL_OUTPUT"
    || error |> member "message" <> `String "Primary rendering failed."
  then
    failwith
      ("Expected a primary rendering failure: " ^ String.escaped (r.stdout ^ r.stderr))

(* Expected text is JSON.stringify(value, null, 2) for the same JavaScript value, without
   a final LF. Compact bytes are those of [Ecma.encode]. *)
let structural () =
  let value =
    `Assoc
      [
        ("name", `String "a\"b/\t");
        ("empty", `List []);
        ("none", `Assoc []);
        ( "rows",
          `List
            [
              `Int 1;
              `Float 1e21;
              `Float 0.1;
              `Float (-0.);
              `Assoc [ ("lone", `String ("x" ^ lone)); ("k\n", `Bool true) ];
              `List [ `List []; `Assoc [ ("z", `Null) ] ];
            ] );
        ("n", `Float 1e-7);
        ("big", `Float 123456789012345680000.);
      ]
  in
  let text =
    String.concat "\n"
      [
        "{";
        {|  "name": "a\"b/\t",|};
        {|  "empty": [],|};
        {|  "none": {},|};
        {|  "rows": [|};
        "    1,";
        "    1e+21,";
        "    0.1,";
        "    0,";
        "    {";
        {|      "lone": "x\ud800",|};
        {|      "k\n": true|};
        "    },";
        "    [";
        "      [],";
        "      {";
        {|        "z": null|};
        "      }";
        "    ]";
        "  ],";
        {|  "n": 1e-7,|};
        {|  "big": 123456789012345680000|};
        "}";
      ]
  in
  let compact =
    {|{"name":"a\"b/\t","empty":[],"none":{},"rows":[1,1e+21,0.1,0,{"lone":"x\ud800","k\n":true},[[],{"z":null}]],"n":1e-7,"big":123456789012345680000}|}
  in
  assert (Ecma.bytes (Ecma.encode value) = compact);
  tree := value;
  let as_text = invoke (Testing.fixture ()) [ "value"; "tree" ] in
  if as_text.stdout <> text ^ "\n" then
    failwith ("Structural text: " ^ String.escaped as_text.stdout);
  assert (as_text.exit_code = 0 && as_text.stderr = "");
  let inline = invoke (Testing.fixture ()) [ "--json"; "value"; "tree" ] in
  delivered inline;
  assert (inline.exit_code = 0 && inline.stdout = inline_envelope compact);
  assert (inline.envelope |> member "payload" |> member "data" = value);
  (* Explicit exports keep the checked bytes and the indented text. *)
  let f = Testing.fixture () in
  let saved = invoke f [ "--json"; "value"; "tree"; "--out=tree.json" ] in
  assert (saved.exit_code = 0 && only_file f = ("/artifacts/tree.json", compact ^ "\n"));
  let f = Testing.fixture () in
  let saved = invoke f [ "value"; "tree"; "--out=tree.txt" ] in
  assert (saved.exit_code = 0 && only_file f = ("/artifacts/tree.txt", text ^ "\n"));
  (* Scalars and empty containers stay on one line. *)
  List.iter
    (fun (value, expected) ->
      tree := value;
      let r = invoke (Testing.fixture ()) [ "value"; "tree" ] in
      if r.stdout <> expected ^ "\n" then
        failwith ("Structural scalar: " ^ String.escaped r.stdout))
    [
      (`List [], "[]");
      (`Assoc [], "{}");
      (`String lone, {|"\ud800"|});
      (`Float 5e-324, "5e-324");
    ];
  (* A binary summary prints the same text and keeps its compact bytes in the receipt. *)
  tree := `Assoc [ ("traceEvents", `List [ `Int 1 ]) ];
  let f = Testing.fixture () in
  let r = invoke f [ "value"; "dump" ] in
  assert (r.exit_code = 0);
  let lines = String.split_on_char '\n' r.stdout in
  if
    List.filteri (fun i _ -> i < 5) lines
    <> [ "{"; {|  "traceEvents": [|}; "    1"; "  ]"; "}" ]
  then failwith ("Structural summary: " ^ String.escaped r.stdout);
  let f = Testing.fixture () in
  let r = invoke f [ "--json"; "value"; "dump" ] in
  assert (r.exit_code = 0 && contains r.stdout {|"summary":{"traceEvents":[1]}|});
  assert (snd (only_file f) = "tree bytes");
  (* Invalid values are refused at construction, as by [Ecma.encode]. *)
  List.iter
    (fun v ->
      match Ecma.structural v with
      | exception Contract_error _ -> ()
      | _ -> failwith "Accepted an invalid structural value.")
    [ `String "\xc3"; `Assoc [ ("a", `Null); ("a", `Null) ]; `Int max_int; `Float nan ];
  (* DEL, a C1 control or a line separator in the text fails the primary check, even in
     JSON mode. The checked data stay in the envelope and a binary is still delivered. *)
  List.iter
    (fun s ->
      let value = `Assoc [ ("w", `String s) ] in
      tree := value;
      List.iter
        (fun args ->
          let r = invoke (Testing.fixture ()) args in
          delivered r;
          failed r;
          assert (r.envelope |> member "payload" |> member "data" = value))
        [ [ "--json"; "value"; "tree" ]; [ "value"; "tree" ] ];
      let r = invoke (Testing.fixture ()) [ "--json"; "value"; "tree" ] in
      let expected =
        {|{"ok":false,"effect":"read","payload":{"kind":"inline","data":|}
        ^ Ecma.bytes (Ecma.encode value)
        ^ {|},"reminders":[],"error":{"message":"Primary rendering failed.","code":"KERNEL_OUTPUT","exitClass":"failed","why":"The bounded response could not be rendered or delivered.","issues":[],"secondary":[]}}|}
        ^ "\n"
      in
      if r.stdout <> expected then failwith ("Primary failure: " ^ String.escaped r.stdout);
      let f = Testing.fixture () in
      let r = invoke f [ "--json"; "value"; "dump" ] in
      delivered r;
      failed r;
      assert (snd (only_file f) = "tree bytes");
      assert (contains r.stdout ({|"summary":|} ^ Ecma.bytes (Ecma.encode value))))
    [ "a" ^ del; "\xc2\x85"; "\xe2\x80\xa8"; "\xe2\x80\xa9" ];
  (* Explicit text keeps its own rendering. *)
  current := ("Plain text", Ecma.encode (`Assoc [ ("a", `List []) ]));
  let r = invoke (Testing.fixture ()) [ "value"; "show" ] in
  assert (r.stdout = "Plain text\n")

let () =
  scalars ();
  keys ();
  invalid ();
  delivery ();
  structural ();
  ordinary ()
