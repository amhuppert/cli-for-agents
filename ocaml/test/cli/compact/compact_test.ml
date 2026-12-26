(* Compact replies and diagnostic excerpts through the library's public read path at the
   8,192-byte minimum budget. Expected bytes follow "Compact replies and excerpts" in the
   native engine design. Room for an excerpt is what the frame and the widest pair of notices
   leave. *)

open Cli_for_agents

let fail fmt = Printf.ksprintf failwith fmt
let show (r : run_result) = String.escaped (r.stdout ^ r.stderr)
let member = Yojson.Basic.Util.member
let keys = function `Assoc fields -> List.map fst fields | _ -> []
let compact = Yojson.Basic.to_string ~std:true
let lines xs = String.concat "" (List.map (fun s -> s ^ "\n") xs)
let size xs = List.fold_left (fun n s -> n + String.length s + 1) 0 xs
let repeat n s = String.concat "" (List.init n (fun _ -> s))
let take n xs = List.filteri (fun i _ -> i < n) xs
let drop n xs = List.filteri (fun i _ -> i >= n) xs
let budget = Limits.minimum_output
let sample_usage = error_kind "SAMPLE_USAGE" Usage "The request needs work."
let lookup_failed = error_kind "LOOKUP_FAILED" Failed "The lookup failed."
let blob = "\x00\xffbinary"

(* "sample", its artifact-eligible level "--full" and the outcome "finish" return
   [!reply request]. "save" exports [blob] with a summary. "lookup" takes a term and
   evaluates [!rules] as guidance. Both may export. A resolver on "spare" lets the
   others run with no policy. *)
let reply : (unit request -> reply) ref = ref (fun _ -> ok (json `Null))
let rules : unit Guidance.rule list ref = ref []

let probe ?(directory = "/artifacts") ~policy () =
  let unit = Input.pure () in
  let handler = lazy (fun request () () -> !reply request) in
  let sample =
    command ~output:Artifact ~context:none ~input:unit
      ~examples:[ ([], "Run the sample.") ]
      (doc "sample" "Run the sample.")
      (read ~levels:[ level ~artifact:true "full" handler ] handler)
  and finishing =
    command ~context:none ~input:unit
      ~examples:[ ([], "Finish the sample.") ]
      (doc "finish" "Finish the sample.")
      (read ~presentation:Outcome handler)
  and save =
    command ~output:Binary ~context:none ~input:unit
      ~examples:[ ([], "Save the blob.") ]
      (doc "save" "Save the blob.")
      (read
         (lazy
           (fun _ () () ->
             binary ~basename:"blob.bin" ~media_type:"application/octet-stream"
               ~summary:
                 (data ~text:(fun () -> "  Saved blob.") (fun () -> `String "blob") ())
               blob)))
  and lookup =
    command ~output:Artifact
      ~context:
        (context
           ~guidance:(fun _ () _ ->
             Guidance.evaluate ~command:"lookup" ~on_fire:ignore !rules ())
           (fun _ -> Ok ()))
      ~input:Input.(required (arg "term" "Term to look up." (string ())))
      ~examples:[ ([ "word" ], "Look up a word.") ]
      (doc "lookup" "Look up a term.")
      (read (lazy (fun request () (_ : string) -> !reply request)))
  and spare =
    command
      ~context:
        (context
           ~artifacts:(fun _ () _ -> { directory = "/unused"; forbidden_roots = [] })
           (fun _ -> Ok ()))
      ~input:unit
      ~examples:[ ([], "Supply a resolver.") ]
      (doc "spare" "Supply a resolver.")
      (read (lazy (fun _ () () -> ok (json `Null))))
  in
  create ~name:"probe" ~version:"1" ~globals:unit
    ~errors:[ sample_usage; lookup_failed ]
    ~doctor:[ "sample" ]
    ?artifacts:(if policy then Some { directory; forbidden_roots = [] } else None)
    ~max_bytes:budget ~on_conflict:ignore
    [ sample; finishing; save; lookup; spare ]

let saving = probe ~policy:true ()
let unsaving = probe ~policy:false ()

let invoke ?(cli = saving) args =
  let f = Testing.fixture () in
  (run ~host:(Testing.host f) cli args, f)

let manifest (r : run_result) = member "artifact" (member "payload" r.envelope)
let artifact_line r = "artifact: " ^ compact (manifest r)
let reason r = member "reason" (manifest r)

let writes f =
  List.length (List.filter (String.starts_with ~prefix:"write ") (Testing.calls f))

let expect name (r : run_result) ~exit ~stdout ~stderr =
  if r.exit_code <> exit || r.stdout <> stdout || r.stderr <> stderr then
    fail "%s: exit %d: %s" name r.exit_code (show r)

let expect_envelope name (r : run_result) expected =
  if compact r.envelope <> expected then fail "%s: envelope %s" name (compact r.envelope)

let respond ?hint ?(issues = []) primary =
  reply :=
    fun request ->
      ok
        ?guidance:
          (Option.map
             (fun action -> Guidance.hint (request.read [ "sample" ]) action)
             hint)
        ~issues
        (data ~text:(fun () -> primary) (fun () -> `Null) ())

let as_text = "the complete response is saved as text in the artifact"
let as_json = "the complete response is saved as JSON in the artifact"

let showing ?(cut = false) ~last kept total omitted saved =
  Printf.sprintf
    "notice: partial output: showing the %s %d of %d lines%s (%d bytes omitted); %s."
    (if last then "last" else "first")
    kept total
    (if cut then Printf.sprintf ", the %s one cut" (if last then "first" else "last")
     else "")
    omitted saved

let pointer ?(saved = "text") n =
  Printf.sprintf
    "notice: inline text output of %d bytes exceeds the %d-byte budget; full response \
     saved as %s in the artifact."
    n budget saved

(* A successful compact envelope: issues in place, then the receipt, then any hint. *)
let spilled ?(format = "text") ?(issues = "[]") ?(hint = "") r n =
  Printf.sprintf
    {|{"ok":true,"effect":"read","reminders":[],"issues":%s,"payload":{"kind":"artifact","artifact":%s,"summary":{"omitted":true},"spill":{"format":"%s","inlineBytes":%d,"maxBytes":%d}}%s}|}
    issues
    (compact (manifest r))
    format n budget hint

let rows = List.init 1500 (Printf.sprintf "row %04d")
let rows_bytes = size rows

(* A default query keeps its head and an outcome its tail, bracketed by one notice. The
   whole text is saved once. *)
let excerpts () =
  let primary = String.concat "\n" rows in
  let hint = "hint: Show: probe sample" in
  respond ~hint:"Show" primary;
  let r, f = invoke [ "sample" ] in
  let art = artifact_line r in
  let widest = showing ~cut:true ~last:false 1500 1500 rows_bytes as_text in
  let k = (budget - size [ widest; widest; art; hint ]) / 9 in
  let notice = showing ~last:false k 1500 (rows_bytes - (9 * k)) as_text in
  expect "head" r ~exit:0
    ~stdout:(lines ((notice :: take k rows) @ [ notice; art; hint ]))
    ~stderr:"";
  expect_envelope "head" r
    (spilled ~hint:{|,"hint":"Show: probe sample"|} r (rows_bytes + 25));
  (match Testing.files f with
  | [ (_, saved) ] when saved = lines (rows @ [ hint ]) && writes f = 1 -> ()
  | _ -> fail "head: saved text");
  respond primary;
  let r, _ = invoke [ "finish" ] in
  let verdict = "outcome: success; effect: read" in
  let art = artifact_line r in
  let widest = showing ~cut:true ~last:true 1500 1500 rows_bytes as_text in
  let k = (budget - size [ widest; widest; art; verdict ]) / 9 in
  let notice = showing ~last:true k 1500 (rows_bytes - (9 * k)) as_text in
  expect "tail" r ~exit:0
    ~stdout:(lines ((notice :: drop (1500 - k) rows) @ [ notice; art; verdict ]))
    ~stderr:""

(* An eligible selected level gets the receipt and pointer without an excerpt. A
   restored hint follows the payload. *)
let selection () =
  let primary = String.concat "\n" rows in
  respond primary;
  let r, f = invoke [ "sample"; "--full" ] in
  expect "level" r ~exit:0
    ~stdout:(lines [ pointer rows_bytes; artifact_line r ])
    ~stderr:"";
  expect_envelope "level" r (spilled r rows_bytes);
  if writes f <> 1 then fail "level: writes";
  respond ~hint:"Show" primary;
  let r, _ = invoke [ "sample"; "--full" ] in
  expect "level with hint" r ~exit:0
    ~stdout:
      (lines [ pointer (rows_bytes + 25); artifact_line r; "hint: Show: probe sample" ])
    ~stderr:"";
  expect_envelope "level with hint" r
    (spilled ~hint:{|,"hint":"Show: probe sample"|} r (rows_bytes + 25))

(* Without a policy the notice says nothing was saved. The text frame leaves out the
   unavailable issue, which the returned envelope keeps. *)
let unsaved () =
  respond (String.concat "\n" rows);
  let r, f = invoke ~cli:unsaving [ "sample" ] in
  let nowhere = "the complete response could not be saved" in
  let widest = showing ~cut:true ~last:false 1500 1500 rows_bytes nowhere in
  let k = (budget - size [ widest; widest ]) / 9 in
  let notice = showing ~last:false k 1500 (rows_bytes - (9 * k)) nowhere in
  expect "unsaved" r ~exit:0
    ~stdout:(lines ((notice :: take k rows) @ [ notice ]))
    ~stderr:"";
  expect_envelope "unsaved" r
    {|{"ok":true,"effect":"read","reminders":[],"issues":[{"code":"KERNEL_OUTPUT","message":"Optional response detail omitted; no artifact available."}],"payload":{"kind":"inline","data":{"omitted":true}}}|};
  if Testing.calls f <> [] then fail "unsaved: host calls"

(* Without an excerpt, the hint goes before any issue and returns once only the issues
   must go. JSON follows the same choices. *)
let pressure () =
  let primary = String.make 2999 'p' in
  let action = "Show " ^ String.make 440 'h' in
  let hint = "hint: " ^ action ^ ": probe sample" in
  let detail i = Printf.sprintf "case %02d %s" i (String.make 392 'i') in
  let printed k = List.init k (fun i -> "issue: warning: " ^ detail i) in
  let listed k =
    compact
      (`List
         (List.init k (fun i ->
              `Assoc [ ("code", `String "warning"); ("message", `String (detail i)) ])))
  in
  let hinted = {|,"hint":|} ^ compact (`String (action ^ ": probe sample")) in
  let run k =
    respond ~hint:action
      ~issues:(List.init k (fun i -> issue "warning" (detail i)))
      primary;
    let r, _ = invoke [ "sample"; "--full" ] in
    (r, size (primary :: printed k) + String.length hint + 1)
  in
  let r, n = run 12 in
  expect "everything" r ~exit:0
    ~stdout:(lines ([ pointer n; artifact_line r ] @ printed 12 @ [ hint ]))
    ~stderr:"";
  expect_envelope "everything" r (spilled ~issues:(listed 12) ~hint:hinted r n);
  let r, n = run 18 in
  expect "hint first" r ~exit:0
    ~stdout:
      (lines
         ([
            "notice: partial output: hint omitted; " ^ as_text ^ ".";
            pointer n;
            artifact_line r;
          ]
         @ printed 18))
    ~stderr:"";
  expect_envelope "hint first" r (spilled ~issues:(listed 18) r n);
  let r, n = run 20 in
  expect "issues next" r ~exit:0
    ~stdout:
      (lines
         [
           "notice: partial output: 20 issues omitted; " ^ as_text ^ ".";
           pointer n;
           artifact_line r;
           hint;
         ])
    ~stderr:"";
  expect_envelope "issues next" r (spilled ~hint:hinted r n);
  let r, f = invoke [ "--json"; "sample"; "--full" ] in
  let saved = match Testing.files f with [ (_, s) ] -> s | _ -> fail "json: saved" in
  let expected = spilled ~format:"json" ~hint:hinted r (String.length saved) in
  expect "json" r ~exit:0 ~stdout:(expected ^ "\n") ~stderr:"";
  expect_envelope "json" r expected

let lead = [ "error: SAMPLE_USAGE: Request failed."; "why: The request needs work." ]
let failed = "outcome: failed; exit: usage; code: SAMPLE_USAGE; effect: read"

let refusal ?details ?issues () =
  reply := fun _ -> Error (refuse (error ?details ?issues sample_usage "Request failed."))

(* An existing error keeps its slot without details or issues, before the receipt. *)
let saved_failure r =
  Printf.sprintf
    {|{"ok":false,"effect":"read","reminders":[],"error":{"message":"Request failed.","why":"The request needs work.","code":"SAMPLE_USAGE","exitClass":"usage","secondary":[]},"payload":{"kind":"artifact","artifact":%s,"summary":{"omitted":true}}}|}
    (compact (manifest r))

(* A failure body over 2,048 bytes keeps whole scalars from its head with room for the
   ellipsis and LF. Omitted bytes exclude the ellipsis and count the retained LF. *)
let cuts () =
  List.iter
    (fun (name, text, kept, omitted) ->
      let details = `Assoc [ ("reason", `String text) ] in
      let line = "details: " ^ compact details in
      assert (String.length line - kept = omitted);
      refusal ~details ();
      let json, _ = invoke [ "--json"; "sample" ] in
      let r, f = invoke [ "sample" ] in
      let notice = showing ~cut:true ~last:false 1 1 omitted as_json in
      expect name r ~exit:2 ~stdout:""
        ~stderr:
          (lines
             (lead
             @ [
                 notice;
                 String.sub line 0 kept ^ "\u{2026}";
                 notice;
                 artifact_line r;
                 failed;
               ]));
      expect_envelope name r (saved_failure r);
      if reason r <> `String "diagnostics_exceeded" then fail "%s: reason" name;
      match Testing.files f with
      | [ (_, saved) ] when saved = json.stdout -> ()
      | _ -> fail "%s: saved JSON" name)
    [
      ("2,049-byte body", String.make 2026 'x', 2044, 4);
      ( "cut before a supplementary character",
        String.make 2021 'a' ^ repeat 10 "\u{1F600}",
        2041,
        42 );
    ]

(* An original failure keeps its head and line limit with an export, writes once and
   returns the compact envelope. A failed export stays secondary to the original error. *)
let exports () =
  refusal ~issues:(List.init 5 (fun i -> issue "warning" (Printf.sprintf "case %d" i))) ();
  let json, _ = invoke [ "--json"; "sample" ] in
  let r, f = invoke [ "sample"; "--out=x.json" ] in
  let notice = showing ~last:false 4 5 23 as_json in
  expect "export" r ~exit:2 ~stdout:""
    ~stderr:
      (lines
         (lead @ [ notice ]
         @ List.init 4 (Printf.sprintf "issue: warning: case %d")
         @ [ notice; artifact_line r; failed ]));
  expect_envelope "export" r (saved_failure r);
  if reason r <> `String "explicit_out" then fail "export: reason";
  if Testing.files f <> [ ("/artifacts/x.json", json.stdout) ] || writes f <> 1 then
    fail "export: files";
  let details = `Assoc [ ("reason", `String "Small.") ] in
  refusal ~details ();
  let r, f = invoke [ "sample"; "--out=none/x.json" ] in
  let why =
    {|Artifact delivery failed for "/artifacts/none/x.json" (artifact directory "/artifacts"): parent directory does not exist; create it or pass a bare filename to --out.|}
  in
  expect "failed export" r ~exit:2 ~stdout:""
    ~stderr:
      (lines
         (lead
         @ [ "details: " ^ compact details; "secondary: KERNEL_OUTPUT: " ^ why; failed ]));
  expect_envelope "failed export" r
    ({|{"ok":false,"effect":"read","reminders":[],"error":{"message":"Request failed.","why":"The request needs work.","code":"SAMPLE_USAGE","exitClass":"usage","secondary":[{"code":"KERNEL_OUTPUT","message":|}
    ^ compact (`String why)
    ^ {|}],"issues":[{"code":"KERNEL_OUTPUT","message":"Optional response detail omitted; no artifact available."}]},"payload":{"kind":"inline","data":{"omitted":true}}}|}
    );
  if Testing.files f <> [] then fail "failed export: files"

(* A binary receipt keeps the original payload slot with its summary. The joined text
   loses its leading white space. *)
let binary_receipt () =
  let r, f = invoke [ "save" ] in
  let m = compact (manifest r) in
  let expected =
    Printf.sprintf
      {|{"ok":true,"effect":"read","payload":{"kind":"artifact","artifact":%s,"summary":"blob"},"reminders":[],"issues":[]}|}
      m
  in
  expect "binary" r ~exit:0 ~stdout:(lines [ "Saved blob."; "artifact: " ^ m ]) ~stderr:"";
  expect_envelope "binary" r expected;
  (match Testing.files f with [ (_, b) ] when b = blob -> () | _ -> fail "binary: file");
  let r, _ = invoke [ "--json"; "save" ] in
  expect "binary JSON" r ~exit:0 ~stdout:(expected ^ "\n") ~stderr:""

let separators n = repeat n "\u{2028}"
let escaped n = repeat n "\\u2028"
let quotes = String.make 900 '\''

(* Escaped separators in the message, reason, reminders, instruction and an optional
   outcome state expand prose, beside a continuation whose shell quoting is long. *)
let press ?outcome () =
  rules :=
    [
      Guidance.reminder ~id:"a" ~commands:[ "lookup" ] ~priority:2 (fun () ->
          Some ("R" ^ separators 161));
      Guidance.reminder ~id:"b" ~commands:[ "lookup" ] ~priority:1 (fun () ->
          Some ("S" ^ separators 161));
    ];
  reply :=
    fun request ->
      Error
        (refuse ?outcome
           ~guidance:(Guidance.instruction ~owner:"l" ("I" ^ separators 332))
           (error
              ~why:("W" ^ separators 169)
              ~continuation:(request.read [ "lookup"; quotes ])
              lookup_failed
              ("M" ^ separators 169)))

(* Compact argv replaces shell quoting before any other choice, and every mandatory
   fact stays. Shell quoting stays while it fits. *)
let references () =
  let shell =
    "continuation: probe lookup -- '"
    ^ String.concat "'\\''" (List.init 901 (fun _ -> ""))
    ^ "'"
  in
  press ();
  let json, _ = invoke [ "--json"; "lookup"; "word" ] in
  let r, f = invoke [ "lookup"; "word" ] in
  let head = [ "error: LOOKUP_FAILED: M" ^ escaped 169; "why: W" ^ escaped 169 ] in
  let trail =
    [
      "reminder: R" ^ escaped 161;
      "reminder: S" ^ escaped 161;
      "outcome: failed; exit: failed; code: LOOKUP_FAILED; effect: read";
      "instruction: I" ^ escaped 332;
    ]
  in
  let argv = {|continuation argv: ["lookup","--","|} ^ quotes ^ {|"]|} in
  expect "argv" r ~exit:1 ~stdout:""
    ~stderr:
      (lines
         (head
         @ [
             argv; pointer ~saved:"JSON" (size (head @ (shell :: trail))); artifact_line r;
           ]
         @ trail));
  let shown = member "error" r.envelope in
  if
    keys r.envelope <> [ "ok"; "effect"; "reminders"; "instruction"; "error"; "payload" ]
    || keys shown
       <> [ "message"; "why"; "code"; "exitClass"; "continuation"; "secondary"; "issues" ]
    || member "continuation" shown <> member "continuation" (member "error" json.envelope)
    || member "issues" shown <> `List []
  then fail "argv: envelope %s" (compact r.envelope);
  (match Testing.files f with
  | [ (_, saved) ] when saved = json.stdout -> ()
  | _ -> fail "argv: saved JSON");
  rules := [];
  let details = `Assoc [ ("reason", `String (String.make 2026 'x')) ] in
  (reply :=
     fun request ->
       Error
         (refuse
            (error ~details
               ~continuation:(request.read [ "lookup"; quotes ])
               lookup_failed "Lookup failed.")));
  let r, _ = invoke [ "lookup"; "word" ] in
  let line = "details: " ^ compact details in
  let notice = showing ~cut:true ~last:false 1 1 4 as_json in
  expect "shell" r ~exit:1 ~stdout:""
    ~stderr:
      (lines
         [
           "error: LOOKUP_FAILED: Lookup failed.";
           "why: The lookup failed.";
           shell;
           notice;
           String.sub line 0 2044 ^ "\u{2026}";
           notice;
           artifact_line r;
           "outcome: failed; exit: failed; code: LOOKUP_FAILED; effect: read";
         ])

let contains s sub =
  let n = String.length sub in
  let rec at i = i + n <= String.length s && (String.sub s i n = sub || at (i + 1)) in
  at 0

let deep n = repeat n ("/" ^ String.make 99 'd')

(* A longer artifact path leaves only the last text choice, with the primary message
   replaced and no error issues. Longer still, with an escaped outcome state, the compact
   JSON goes to the text channel. Each publishes once. *)
let last_choices () =
  press ();
  let r, f =
    invoke ~cli:(probe ~directory:(deep 11) ~policy:true ()) [ "lookup"; "word" ]
  in
  let shown = member "error" r.envelope in
  let printed = String.split_on_char '\n' r.stderr in
  if
    r.exit_code <> 1 || r.stdout <> ""
    || member "message" shown <> `String "Primary diagnostic detail omitted."
    || List.mem "issues" (keys shown)
    || (not (List.mem "error: LOOKUP_FAILED: Primary diagnostic detail omitted." printed))
    || (not
          (List.mem
             ("notice: partial output: error message omitted; " ^ as_json ^ ".")
             printed))
    || writes f <> 1
  then fail "last text choice: %s" (show r);
  press ~outcome:(outcome ("S" ^ separators 79)) ();
  let r, f =
    invoke ~cli:(probe ~directory:(deep 16) ~policy:true ()) [ "lookup"; "word" ]
  in
  if
    r.exit_code <> 1 || r.stdout <> ""
    || r.stderr <> compact r.envelope ^ "\n"
    || String.length r.stderr > budget
    || member "message" (member "error" r.envelope)
       <> `String "Primary diagnostic detail omitted."
    || writes f <> 1
  then fail "emergency JSON: %s" (show r);
  rules := []

let missing_parent =
  {|Artifact delivery failed for "/artifacts/none/x.json" (artifact directory "/artifacts"): parent directory does not exist; create it or pass a bare filename to --out.|}

let entry code message = `Assoc [ ("code", `String code); ("message", `String message) ]

(* A handler instruction against a rule, three hints into another CLI and a failed
   export make five secondary failures. With four original ones they stay whole. Five
   body lines overflow the diagnostics, and the five collapse to one per code in first
   order, with a notice. *)
let collapsed () =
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
      ~artifacts:{ directory = "/artifacts"; forbidden_roots = [] }
      [ elsewhere ]
  in
  ignore (run ~host:(Testing.host (Testing.fixture ())) other [ "elsewhere" ]);
  let stale = match !found with Some r -> r | None -> fail "no invocation" in
  rules :=
    Guidance.steering ~id:"rule" ~commands:[ "lookup" ] (fun () ->
        Some (Guidance.instruction ~owner:"rule" "Second."))
    :: List.init 3 (fun i ->
        Guidance.steering ~id:(Printf.sprintf "stale-%d" i) ~commands:[ "lookup" ]
          (fun () -> Some (Guidance.hint stale "Look elsewhere")));
  let attempt issues =
    (reply :=
       fun _ ->
         Error
           (refuse
              ~guidance:(Guidance.instruction ~owner:"handler" "First.")
              (error ~issues lookup_failed "Lookup failed.")));
    let r, _ = invoke [ "lookup"; "word"; "--out=none/x.json" ] in
    let secondary = member "secondary" (member "error" r.envelope) in
    let printed =
      List.filter
        (String.starts_with ~prefix:"secondary: ")
        (String.split_on_char '\n' r.stderr)
    in
    (r, secondary, printed)
  in
  let contract = "Hint references an invalid invocation." in
  let r, secondary, printed = attempt [] in
  if
    r.exit_code <> 1
    || secondary
       <> `List
            ([ entry "KERNEL_GUIDANCE" "Required instructions conflict." ]
            @ List.init 3 (fun _ -> entry "KERNEL_CONTRACT" contract)
            @ [ entry "KERNEL_OUTPUT" missing_parent ])
    || List.length printed <> 5
    || contains r.stderr "collapsed"
  then fail "whole secondaries: %s" (show r);
  let r, secondary, printed =
    attempt (List.init 4 (fun i -> issue "warning" (Printf.sprintf "case %d" i)))
  in
  let codes = [ "KERNEL_GUIDANCE"; "KERNEL_CONTRACT"; "KERNEL_OUTPUT" ] in
  if
    r.exit_code <> 1
    || secondary <> `List (List.map (fun c -> entry c "Omitted.") codes)
    || printed <> List.map (fun c -> "secondary: " ^ c ^ ": Omitted.") codes
    || not (contains r.stderr "; secondary failures collapsed by code; ")
  then fail "collapsed secondaries: %s" (show r);
  rules := []

(* An outcome tail keeps whole scalars from the end of one line. The cut falls inside
   a supplementary character, which goes with the omitted bytes. *)
let tail_cut () =
  let line = "x" ^ repeat 2500 "\u{1F600}" in
  respond line;
  let r, _ = invoke [ "finish" ] in
  let verdict = "outcome: success; effect: read" in
  let art = artifact_line r in
  let total = String.length line + 1 in
  let widest = showing ~cut:true ~last:true 1 1 total as_text in
  let room =
    budget - size [ widest; widest; art; verdict ] - 1 - String.length "\u{2026}"
  in
  if room mod 4 = 0 then fail "tail cut: the room ends on a scalar boundary";
  let kept = room / 4 * 4 in
  let notice = showing ~cut:true ~last:true 1 1 (total - kept - 1) as_text in
  expect "tail cut" r ~exit:0
    ~stdout:
      (lines
         [
           notice;
           "\u{2026}" ^ String.sub line (String.length line - kept) kept;
           notice;
           art;
           verdict;
         ])
    ~stderr:""

(* A failed export replacing a success puts the payload before the delivery error and
   its issues before secondary. Its issue prints unless a notice covers it. *)
let delivery_error () =
  let expected =
    {|{"ok":false,"effect":"read","reminders":[],"payload":{"kind":"inline","data":{"omitted":true}},"error":{"message":"Artifact delivery failed.","why":|}
    ^ compact (`String missing_parent)
    ^ {|,"code":"KERNEL_OUTPUT","exitClass":"failed","issues":[{"code":"KERNEL_OUTPUT","message":"Optional response detail omitted; no artifact available."}],"secondary":[]}}|}
  in
  let head =
    [ "error: KERNEL_OUTPUT: Artifact delivery failed."; "why: " ^ missing_parent ]
  in
  let verdict = "outcome: failed; exit: failed; code: KERNEL_OUTPUT; effect: read" in
  respond "Done.";
  let r, _ = invoke [ "sample"; "--out=none/x.json" ] in
  expect "delivery error" r ~exit:1 ~stdout:""
    ~stderr:
      (lines
         (head
         @ [
             "issue: KERNEL_OUTPUT: Optional response detail omitted; no artifact \
              available.";
             verdict;
           ]));
  expect_envelope "delivery error" r expected;
  respond ~hint:"Show" "Done.";
  let r, _ = invoke [ "sample"; "--out=none/x.json" ] in
  expect "delivery error without its hint" r ~exit:1 ~stdout:""
    ~stderr:
      (lines
         (head
         @ [
             "notice: partial output: hint omitted; the complete response could not be \
              saved.";
             verdict;
           ]));
  expect_envelope "delivery error without its hint" r expected

(* A command's failure detail allowance replaces the four-line and 2,048-byte body
   limits in both the overflow check and the excerpt. Another command keeps them. *)
let failure_allowance () =
  let body = List.init 60 (fun i -> Printf.sprintf "%02d %s" i (String.make 96 'f')) in
  let shown = ref body in
  let failing name ?failure_detail () =
    command ?failure_detail ~context:none ~input:(Input.pure ())
      ~examples:[ ([], "Fail with detail.") ]
      (doc name "Fail with detail.")
      (read
         (lazy
           (fun _ () () ->
             Error
               (refuse
                  ~data:
                    (data
                       ~text:(fun () -> String.concat "\n" !shown)
                       (fun () -> `Null)
                       ())
                  (error lookup_failed "Lookup failed.")))))
  in
  let cli =
    create ~name:"probe" ~version:"1" ~globals:(Input.pure ()) ~errors:[ lookup_failed ]
      ~doctor:[ "detailed" ]
      ~artifacts:{ directory = "/artifacts"; forbidden_roots = [] }
      ~max_bytes:budget ~on_conflict:ignore
      [ failing "detailed" ~failure_detail:2500 (); failing "plain" () ]
  in
  let invoke args =
    let f = Testing.fixture () in
    (run ~host:(Testing.host f) cli args, f)
  in
  let lead = [ "error: LOOKUP_FAILED: Lookup failed."; "why: The lookup failed." ] in
  let verdict = "outcome: failed; exit: failed; code: LOOKUP_FAILED; effect: read" in
  shown := take 20 body;
  let r, f = invoke [ "detailed" ] in
  expect "within the allowance" r ~exit:1 ~stdout:""
    ~stderr:(lines (lead @ !shown @ [ verdict ]));
  if writes f <> 0 then fail "within the allowance: saved";
  let r, f = invoke [ "plain" ] in
  if
    writes f <> 1
    || not (contains r.stderr (showing ~last:false 4 20 (size (drop 4 !shown)) as_json))
  then fail "without an allowance: %s" (show r);
  shown := body;
  let r, f = invoke [ "detailed" ] in
  let rec fitting k = if size (take (k + 1) body) <= 2500 then fitting (k + 1) else k in
  let kept = fitting 0 in
  let notice = showing ~last:false kept 60 (size (drop kept body)) as_json in
  expect "beyond the allowance" r ~exit:1 ~stdout:""
    ~stderr:
      (lines (lead @ [ notice ] @ take kept body @ [ notice; artifact_line r; verdict ]));
  if writes f <> 1 then fail "beyond the allowance: saved %d" (writes f)

let () =
  failure_allowance ();
  excerpts ();
  selection ();
  unsaved ();
  pressure ();
  cuts ();
  exports ();
  binary_receipt ();
  references ();
  last_choices ();
  collapsed ();
  tail_cut ();
  delivery_error ()
