open Cli_for_agents

let doc = doc ~description:"Example."
let problem = error_kind "PROBLEM" Failed "Review the input."
let sample = [ ([], "Inspect.") ]

let doctor =
  command ~input:(Input.pure ()) ~context:none ~examples:sample (doc "status" "Inspect.")
    (read (lazy (fun _ () () -> ok (Ecma.structural (`Assoc [ ("ready", `Bool true) ])))))

let p =
  payload ~max_bytes:1024 ~text_input:("text", "body", "Text.")
    ~combined_why:"Check both sources."
    ~examples:[ (`Assoc [], "Empty.") ]
    (lazy
      (function
      | `Assoc fields when List.mem ("invalid", `Bool true) fields ->
          Error [ issue "schema" "Invalid data." ]
      | v -> Ok v))

let save =
  command ~input:(Input.pure ()) ~context:none
    ~examples:[ ([ "--file=data" ], "Save.") ]
    (doc "save" "Save.")
    (mutation ~check:"check" p
       ~prepare:(lazy (fun _ () () v -> Ok (prepared ~preview:v ~text:"Ready." ())))
       ~commit:
         (lazy
           (fun _ () () ~hash () ->
             Applied
               ( recovery ("item", "1") [],
                 ok ~outcome:(outcome ~id:"1" "saved") (json (`String hash)) ))))

let single = String.concat "" (List.init 2600 (fun _ -> "🌍"))
let long = "first\n" ^ single ^ "\nlast"

let read_command ?output ?levels ?failure_detail ?max_bytes ?presentation
    ?(context = none) path f =
  command ?output ?failure_detail ?max_bytes ~input:(Input.pure ()) ~context
    ~examples:sample (doc path "Inspect.")
    (read ?levels ?presentation (lazy (fun _ () () -> f ())))

let large () = ok (Ecma.data ~text:long (Ecma.encode (`String long)))

let levels =
  [
    level "more" (lazy (fun _ () () -> large ()));
    level ~artifact:true "full" (lazy (fun _ () () -> large ()));
  ]

let fail ?(text = "one\n\nthree\nfour\nfive") () =
  Error
    (refuse
       ~data:(Ecma.data ~text (Ecma.encode `Null))
       (error
          ~issues:[ issue "bad" "Review." ]
          ~details:(`Assoc [ ("x", `Int 1) ])
          problem "Failed."))

let guide path text =
  let context =
    context
      ~guidance:(fun _ () report ->
        let rule =
          Guidance.reminder ~id:"review" ~priority:1 ~commands:[ path ] (fun () ->
              if Reply.guided report.result then Some text else None)
        in
        Guidance.evaluate ~command:path ~on_fire:ignore [ rule ] ())
      (fun _ -> Ok ())
  in
  read_command ~context path (fun () ->
      ok ~guidance:(Guidance.instruction ~owner:"ops" "Stop.") (json `Null))

(* A conflict, combined reminder overflow, failed release and failed renderer
   make four secondary failures before any publication failure. *)
let pressure =
  let commands = [ "pressure" ] in
  let guidance _ () report =
    let reminder id c =
      Guidance.reminder ~id ~priority:1 ~commands (fun () ->
          if Reply.guided report.result then Some (String.make 600 c) else None)
    in
    let wait =
      Guidance.steering ~id:"wait" ~commands (fun () ->
          Some (Guidance.instruction ~owner:"rule" "Wait."))
    in
    Guidance.evaluate ~command:"pressure" ~on_fire:ignore
      [ reminder "a" 'a'; reminder "b" 'b'; wait ]
      ()
  in
  let context =
    context ~guidance ~release:(fun () -> failwith "Release failed.") (fun _ -> Ok ())
  in
  read_command ~context ~output:Artifact "pressure" (fun () ->
      let data = data ~text:(fun () -> failwith "Render failed.") (fun () -> `Null) () in
      let issues = List.init 4 (fun _ -> issue "bad" "Review.") in
      Error
        (refuse ~data
           ~guidance:(Guidance.instruction ~owner:"ops" "Stop.")
           (error ~issues problem "Failed.")))

let crowded =
  let run =
    lazy
      (fun request () () ->
        let guidance =
          Guidance.hint (request.read [ "crowded" ]) ("Show " ^ String.make 440 'h')
        in
        let issues = List.init 20 (fun _ -> issue "warning" (String.make 400 'i')) in
        ok ~guidance ~issues (json `Null))
  in
  command ~max_bytes:8192 ~input:(Input.pure ()) ~context:none ~examples:sample
    (doc "crowded" "Inspect.")
    (read ~levels:[ level ~artifact:true "full" run ] run)

let paired =
  let guidance _ () _ =
    let rule =
      Guidance.reminder ~id:"review" ~priority:1 ~commands:[ "paired" ] (fun () ->
          Some "Review.")
    in
    Guidance.evaluate ~command:"paired"
      ~on_fire:(fun _ -> failwith "Sink failed.")
      [ rule ] ()
  in
  let context = context ~guidance (fun _ -> Ok ()) in
  read_command ~context "paired" (fun () ->
      Error
        (Ecma.refuse
           (error
              ~details:(`Assoc [ ("z", `Int 9); ("marker", `String "\x7f") ])
              ~issues:[ issue ~path:[ Key "a" ] "bad" "Review." ]
              problem "Failed.")))

let listing =
  command ~input:(Input.pure ()) ~context:none ~examples:sample (doc "listing" "Inspect.")
    (read
       (lazy
         (fun request () () ->
           let reveal = request.read [ "status" ] in
           let item = elide ~max_bytes:4 ~reveal (`String "🌍") in
           ok (Ecma.structural (page ~total:2 ~more:reveal [ item ])))))

(* Row 5 cannot fit any page, and other rows vary in length and encoded size. *)
let rows =
  List.init 40 (fun id ->
      let n = if id = 5 then 2500 else id * 37 mod 90 in
      (id, String.concat "" (List.init n (fun _ -> "🌍"))))

let row (id, text) = `Assoc [ ("id", `Int id); ("text", `String text) ]

let audit page =
  let open Yojson.Basic.Util in
  let omission = member "omission" page in
  let line row =
    if member "elided" row = `Null then
      Printf.sprintf "%d %s" (member "id" row |> to_int) (member "text" row |> to_string)
    else
      Printf.sprintf "hint: row %d withheld (%d bytes)"
        (member "sourceIndex" row |> to_int)
        (member "bytes" row |> to_int)
  in
  let text =
    String.concat "\n"
      (List.map line (member "items" page |> to_list)
      @ [ ""; "Omission: " ^ Ecma.bytes (Ecma.encode omission) ])
  in
  Ecma.data ~text
    (Ecma.encode (`Assoc [ ("findings", page); ("returned", member "returned" omission) ]))

let pages ?respond path =
  let input =
    Input.(default "0" (flag "from" "First row." (integer ~min:0 ~max:100 ())))
  in
  command ~max_bytes:8192 ~input ~context:none ~examples:sample (doc path "Inspect.")
    (read
       (lazy
         (fun request () from ->
           let at id = request.read [ path; "--from=" ^ string_of_int id ] in
           let items =
             List.filter (fun (id, _) -> id >= from && id < from + 30) rows
           in
           let page =
             fit_page ~budget:8192 ?respond
               ~more:(from + 30 < List.length rows)
               ~reveal:(fun n -> at (from + n))
               ~detail:(fun (id, _) -> at id)
               row items
           in
           ok (Option.value ~default:Ecma.structural respond page))))

(* The check of a write that exports bytes is still an ordinary read. *)
let stamp =
  let p =
    payload ~max_bytes:1024
      ~examples:[ (`Assoc [], "Empty.") ]
      (lazy (fun _ -> Ok ()))
  in
  command ~output:Binary ~input:(Input.pure ()) ~context:none
    ~examples:
      [
        ([ "--file=data" ], "Save.");
        ([ "--file=data"; "--out=copy" ], "Name the export.");
      ]
    (doc "stamp" "Save.")
    (mutation ~check:"stamp-check" p
       ~prepare:(lazy (fun _ () () () -> Ok (prepared ~text:"Ready." ())))
       ~commit:
         (lazy
           (fun _ () () ~hash:_ () ->
             Applied
               ( recovery ("item", "1") [],
                 binary ~basename:"stamp.bin" ~media_type:"application/octet-stream"
                   ~summary:(Ecma.structural (`Int 1))
                   "\001" ))))

let commands =
  [
    doctor;
    save;
    listing;
    read_command ~max_bytes:8192 ~levels "large" large;
    read_command ~max_bytes:8192 ~presentation:Outcome "tail" large;
    read_command ~max_bytes:8192 ~output:Artifact "planned" (fun () ->
        ok (Ecma.data ~text:single (Ecma.encode (`String single))));
    read_command "fail" fail;
    read_command "wide" (fail ~text:single);
    read_command ~failure_detail:1024 "detail" fail;
    read_command ~failure_detail:3 "tiny" fail;
    paired;
    read_command "ordered" (fun () ->
        ok
          (Ecma.structural
             (`Assoc
                [
                  ("z", `Float 1e-7);
                  ( "a",
                    `List
                      [
                        `Float (-0.);
                        `String "🌍";
                        `Float 1e20;
                        `String "\xed\xa0\x80";
                        `String {|\udfff|};
                        `Assoc [ ("\xed\xbf\xbf", `Bool true) ];
                      ] );
                ])));
    read_command ~output:Binary "binary" (fun () ->
        binary ~basename:"export.bin" ~media_type:"application/octet-stream"
          ~summary:(Ecma.structural (`Int 3))
          "\000\255x");
    guide "guided" "Review.";
    guide "oversized" (String.make 1100 'x');
    pressure;
    crowded;
    read_command "labels" (fun () ->
        ok
          (Ecma.data
             ~text:"a\n\n \u{a0}Hint: b\n\noutcome: c\nhinted: d\u{a0}\n \u{3000}"
             (Ecma.encode `Null)));
    pages "pages";
    pages ~respond:audit "audit";
    stamp;
  ]
  @ Input_peer.commands @ Help_peer.commands

let on_spill (s : Spill.t) =
  Out_channel.with_open_text "spill" (fun ch ->
      Printf.fprintf ch "%s %s %s %d %d" s.command_path
        (Option.value ~default:"-" s.level)
        (if s.format = Json then "json" else "text")
        s.inline_bytes s.max_bytes)

(* Inject cancellation at a host boundary without depending on signal timing. *)
let cancelled_run cli stage =
  let stopped = ref (stage = "start") in
  let after name value =
    if stage = name then stopped := true;
    value
  in
  let h = Host.unix in
  let host =
    {
      h with
      read_file =
        (fun ~cancelled ~max_bytes path ->
          after "read" (h.read_file ~cancelled ~max_bytes path));
      canonical =
        (fun path ->
          after
            (if path = "artifacts" then "policy" else "destination")
            (h.canonical path));
      publish =
        (fun ~replace path bytes -> after "publish" (h.publish ~replace path bytes));
    }
  in
  let r =
    run ~host ~cancelled:(fun () -> !stopped) cli (List.tl (Array.to_list Sys.argv))
  in
  assert !stopped;
  print_string r.stdout;
  prerr_string r.stderr;
  exit r.exit_code

let () =
  if Array.length Sys.argv = 2 && Sys.argv.(1) = "decode" then
    match decode_envelope (In_channel.input_all stdin) with
    | Error reason ->
        prerr_endline reason;
        exit 1
    | Ok _ -> ()
  else
    let directory = Option.value ~default:"artifacts" (Sys.getenv_opt "PEER_DIRECTORY") in
    let cli =
      create ~name:"peer" ~version:"1" ~globals:(Input.pure ()) ~doctor:[ "status" ]
        ~artifacts:{ directory; forbidden_roots = [] }
        ~groups:Help_peer.groups ~flows:Help_peer.flows ~documentation:"docs"
        ~help_context:Help_peer.help_context ~errors:[ problem ] ~on_conflict:ignore
        commands
    in
    match Sys.getenv_opt "PEER_CANCEL" with
    | Some stage -> cancelled_run cli stage
    | None when Sys.argv = [| Sys.argv.(0); "reference" |] ->
        print_string (Reference.render cli)
    | None -> main ~on_spill cli
