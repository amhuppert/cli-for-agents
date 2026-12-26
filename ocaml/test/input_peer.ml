open Cli_for_agents

let input =
  let open Input in
  let+ _ = optional (flag "url" "Address." url)
  and+ _ =
    optional (flag "code" "Find a code." (pattern ~description:"a code" {|[A-Z]{2}\d+|}))
  and+ _ = optional (flag "tag" "Tag." (pattern ~description:"one scalar" "^.$"))
  and+ _ =
    optional
      (flag "custom" "Custom."
         (matching ~pattern:"(a|b)" ~description:"a or b" (fun x -> x = "a" || x = "b")))
  and+ body = optional (flag ~file_max:16 "body" "Prose." (string ~max_length:6 ()))
  and+ _ = optional (flag "n" "Count." (integer ~min:0 ~max:5 ()))
  and+ _ = optional (flag "fast" "Speed." bool)
  and+ _ = optional (flag "item" "Item." (id ~domain:"item"))
  and+ _ = optional (flag "mode" "Mode." (enum [ ("a", ()); ("b", ()) ]))
  and+ _ = optional (flag "source" "File." (file ~max_bytes:32)) in
  Option.value ~default:"" body

let origin ({ source; name; path } : origin) =
  let kind =
    match source with
    | Argument -> "argument"
    | Flag -> "flag"
    | Global -> "global"
    | Payload -> "payload"
  in
  `Assoc [ ("kind", `String kind); ("name", `String name); ("path", `String path) ]

let commands : unit command list =
  [
    command ~input ~context:none
      ~examples:[ ([], "Inspect.") ]
      (doc ~description:"Example." "inputs" "Inspect inputs.")
      (read
         (lazy
           (fun request () body ->
             let files = `List (List.map origin request.input_files) in
             ok
               (Ecma.structural
                  (`Assoc [ ("body", `String body); ("inputFiles", files) ])))));
  ]
