open Cli_for_agents

let doctor =
  command ~input:(Input.pure ()) ~context:none
    ~examples:[ ([], "Inspect.") ]
    (doc "status" "Inspect.")
    (read (lazy (fun _ () () -> ok (json (`Assoc [ ("ready", `Bool true) ])))))

let p =
  payload ~max_bytes:1024 ~text_input:("text", "body", "Text.")
    ~examples:[ (`Assoc [], "Empty.") ]
    (lazy (fun v -> Ok v))

let save =
  command ~input:(Input.pure ()) ~context:none
    ~examples:[ ([ "--file=data" ], "Save.") ]
    (doc "save" "Save.")
    (mutation ~check:"check" p
       ~prepare:(lazy (fun _ () () v -> Ok (prepared ~preview:v ())))
       ~commit:
         (lazy
           (fun _ () () ~hash () ->
             Applied
               ( recovery ("item", "1") [],
                 ok ~outcome:(outcome ~id:"1" "saved") (json (`String hash)) ))))

let () =
  if Array.length Sys.argv = 2 && Sys.argv.(1) = "decode" then
    match decode_envelope (In_channel.input_all stdin) with
    | Error reason ->
        prerr_endline reason;
        exit 1
    | Ok _ -> ()
  else
    main
      (create ~name:"peer" ~version:"1" ~globals:(Input.pure ()) ~doctor:[ "status" ]
         ~artifacts:{ directory = "artifacts"; forbidden_roots = [] }
         [ doctor; save ])
