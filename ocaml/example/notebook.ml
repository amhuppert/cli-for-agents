open Cli_for_agents

let missing = error_kind "NOT_FOUND" Failed "No note with that identifier exists."

let exists =
  error_kind "EXISTS" Failed "Choose a new identifier or read the existing note."

let unavailable = error_kind "UNAVAILABLE" Connection "Check the notebook directory."

let globals =
  Input.(default "notes" (flag "root" "Notebook directory." (string ~min_length:1 ())))

let note_id =
  Input.(
    required
      (arg "id" "Note identifier."
         (pattern ~description:"letters, digits and hyphens" "^[a-zA-Z0-9-]+$")))

let store =
  context (fun request ->
      let path = request.globals in
      if Sys.file_exists path && Sys.is_directory path then Ok path
      else Error (error unavailable "The notebook directory is missing."))

let doctor =
  command ~context:none ~input:(Input.pure ())
    ~examples:[ ([], "Inspect the configured directory.") ]
    (doc "doctor" "Check the notebook.")
    (read
       (lazy
         (fun request () () ->
           let path = request.globals in
           ok
             (json
                (`Assoc
                   [
                     ("directory", `String path);
                     ("available", `Bool (Sys.file_exists path && Sys.is_directory path));
                   ])))))

let show =
  command ~context:store ~input:note_id ~output:Artifact
    ~examples:[ ([ "n1" ], "Read note n1.") ]
    (doc "note show" "Show a saved note.")
    (read
       (lazy
         (fun request dir id ->
           let file = Filename.concat dir id in
           if not (Sys.file_exists file) then
             Error (refuse (error missing "Note not found."))
           else
             let body =
               Host.read ~cancelled:request.cancelled request.host ~max_bytes:65536 file
             in
             ok
               (data ~text:Fun.id
                  (fun s -> `Assoc [ ("id", `String id); ("text", `String s) ])
                  body))))

let note =
  payload ~max_bytes:65536
    ~text_input:("text", "text", "Note body.")
    ~examples:
      [ (`Assoc [ ("text", `String "Remember the milk.") ], "Save a shopping reminder.") ]
    (lazy
      (function
      | `Assoc [ ("text", `String s) ] when String.trim s <> "" -> Ok s
      | _ ->
          Error
            [ issue ~path:[ Key "text" ] "invalid_text" "Supply a nonempty text field." ]))

let add =
  command ~context:store ~input:note_id
    ~examples:[ ([ "n1"; "--text"; "Remember the milk." ], "Create note n1.") ]
    (doc "note add" "Create a new note.")
    (mutation ~check:"note check" note
       ~prepare:
         (lazy
           (fun _ dir id body ->
             let path = Filename.concat dir id in
             if Sys.file_exists path then
               Error (refuse (error exists "Note already exists."))
             else
               Ok
                 (prepared
                    ~preview:
                      (`Assoc [ ("id", `String id); ("bytes", `Int (String.length body)) ])
                    (path, body))))
       ~commit:
         (lazy
           (fun request dir id ~hash:_ (path, body) ->
             let saved = recovery ("note", id) [] in
             let guidance =
               Guidance.hint
                 (request.read [ "note"; "show"; "--root=" ^ dir; "--"; id ])
                 "Read the note"
             in
             let temp, oc = Filename.open_temp_file ~temp_dir:dir ".note-" ".tmp" in
             Fun.protect
               ~finally:(fun () ->
                 close_out_noerr oc;
                 Sys.remove temp)
               (fun () ->
                 output_string oc body;
                 close_out oc;
                 match Unix.link temp path with
                 | () ->
                     Applied
                       ( saved,
                         ok ~guidance ~outcome:(outcome ~id "created")
                           (json (`Assoc [ ("id", `String id) ])) )
                 | exception Unix.Unix_error (Unix.EEXIST, _, _) ->
                     Not_applied (refuse (error exists "Note already exists."))))))

let () =
  main
    (create ~name:"notebook" ~version:"1" ~globals ~doctor:[ "doctor" ]
       ~artifacts:{ directory = ".notebook-output"; forbidden_roots = [] }
       ~groups:[ doc "note" "Read and save notes." ]
       ~errors:[ unavailable; missing; exists ]
       [ doctor; show; add ])
