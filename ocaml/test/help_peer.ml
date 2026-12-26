open Cli_for_agents

let groups = [ doc ~description:"Inspect documents." "docs" "Documents." ]

let flows =
  [
    {
      id = "browse";
      steps = [ ("docs unlock", "Unlock first."); ("docs show", "Read one document.") ];
    };
  ]

let help_context =
  help_context ~max_bytes:256 (fun ~path ~env:_ ~cancelled:_ ->
      [ "Context for " ^ path; "Ready." ])

let offline : (unit, unit, unit) action =
  read (lazy (fun _ () () -> failwith "Help loaded a handler."))

let show =
  let input =
    let open Input in
    let+ _ = required (arg "view" "View." (enum [ ("draft", ()); ("final", ()) ]))
    and+ _ = many (flag "tag" "Tag." (string ~min_length:1 ~max_length:64 ()))
    and+ _ = default "2" (flag "size" "Size." (integer ~min:1 ~max:5 ()))
    and+ _ = optional (flag ~env:"TOKEN" "token" "Access." (string ())) in
    ()
  in
  let documentation =
    doc "docs show" "Show." ~description:"Read a document." ~dynamic:true
      ~skills:[ ("guide.md", "Before reading.") ]
      ~sections:
        [
          Paragraphs ("Scope", [ "One document." ]);
          Bullets ("Views", [ "Draft"; "Final" ]);
        ]
      ~related:[ ("status", "Check readiness.") ]
  in
  command ~context:none ~input
    ~examples:[ ([ "--tag=first"; "--tag=two words"; "draft" ], "Inspect a draft.") ]
    documentation offline

let unlock =
  let input =
    let open Input in
    let+ _ = required (arg "id" "Document." (string ()))
    and+ _ = optional (flag "preview" "Preview." bool)
    and+ _ = required (flag ~secret:true "password" "Password." (string ())) in
    ()
  in
  command ~context:none ~input
    ~examples:[ ([ "paper"; "--preview"; "--password=hidden" ], "Unlock.") ]
    (doc "docs unlock" "Unlock." ~description:"Access a document.")
    offline

let commands = [ show; unlock ]
