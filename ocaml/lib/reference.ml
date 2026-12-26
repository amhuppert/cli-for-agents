open Protocol
open Command
open Registry

type problem =
  | Missing_root
  | Outside_root
  | Missing_file
  | Invalid_reference
  | Invalid_example of issue list

type finding = { command : string; reference : string; problem : problem }
type validation = { checked : int; findings : finding list }

type update = {
  validation : validation;
  changed : bool;
  generated_bytes : int;
  document_bytes : int;
  max_bytes : int;
}

let selected cli = function
  | None -> cli.nodes
  | Some paths ->
      let rec ancestors p = if p = "" then [ "" ] else p :: ancestors (parent p) in
      let all =
        List.concat_map
          (fun p ->
            match (node cli.nodes p).entry with
            | None -> raise (Contract_error ("Reference selection needs a leaf: " ^ p))
            | Some e -> ancestors p @ List.concat_map ancestors (Option.to_list e.twin))
          paths
      in
      List.filter (fun n -> n.doc.path = "" || List.mem n.doc.path all) cli.nodes

let render ?commands cli =
  let documented = List.map (fun n -> n.doc.path) (selected cli commands) in
  let blocks =
    List.map
      (fun p ->
        "## "
        ^ (if p = "" then cli.name else p)
        ^ "\n\n"
        ^ snd (Help.project ~documented cli p))
      documented
  in
  String.concat "\n" blocks ^ "\n## Exit codes\n\n" ^ snd (Help.exit_codes cli)

let validate ?(host = Host.unix) ?commands cli =
  let seen = Hashtbl.create 10 and checked = ref 0 and findings = ref [] in
  let root =
    lazy
      (try
         Option.bind cli.documentation (fun p ->
             let r = host.canonical p in
             if host.kind r = Host.Directory then Some r else None)
       with _ -> None)
  in
  let visit n =
    let command =
      match n.entry with
      | None -> n.doc.path
      | Some { command = Command c; _ } -> c.doc.path
    in
    if not (Hashtbl.mem seen command) then (
      Hashtbl.add seen command ();
      let add reference problem =
        findings := { command; reference; problem } :: !findings
      in
      let examples p =
        let decode = Lazy.force p.decode in
        List.iteri
          (fun i (v, _) ->
            incr checked;
            match decode v with
            | Ok _ -> ()
            | Error issues ->
                add (Printf.sprintf "payload.examples[%d]" i) (Invalid_example issues))
          p.info.examples
      in
      (match n.entry with
      | Some { command = Command c; _ } -> (
          match c.action with
          | Payload_read (p, _) -> examples p
          | Mutation m -> examples m.payload
          | _ -> ())
      | _ -> ());
      List.iter
        (fun (p, _) ->
          incr checked;
          match Lazy.force root with
          | None -> add p Missing_root
          | Some dir -> (
              try
                let path = host.canonical (Filename.concat dir p) in
                if path = dir || not (Host.within dir path) then add p Outside_root
                else if host.kind path <> Host.File then add p Missing_file
              with _ -> add p Invalid_reference))
        n.doc.skills)
  in
  List.iter visit (selected cli commands);
  { checked = !checked; findings = List.rev !findings }

let marker_name name = String.length name <= 64 && matches "[A-Z][A-Z0-9 _-]*" name

let replace marker generated document =
  check (marker_name marker) "Invalid reference marker.";
  check (String.is_valid_utf_8 document) "Invalid UTF-8 reference document.";
  let nested = Str.regexp {|<!-- \(BEGIN\|END\) GENERATED |} in
  let no_markers text =
    try
      ignore (Str.search_forward nested text 0);
      raise (Contract_error "Nested reference markers.")
    with Not_found -> ()
  in
  no_markers generated;
  let active = ref None
  and seen = ref []
  and start = ref None
  and finish = ref None
  and offset = ref 0 in
  let pattern =
    Str.regexp {|^<!-- \(BEGIN\|END\) GENERATED \([A-Z][A-Z0-9 _-]*\) -->$|}
  in
  List.iter
    (fun raw ->
      let cr = String.ends_with ~suffix:"\r" raw in
      let line = if cr then String.sub raw 0 (String.length raw - 1) else raw in
      let next = !offset + String.length raw + 1 in
      if Str.string_match pattern line 0 then (
        let kind = Str.matched_group 1 line and name = Str.matched_group 2 line in
        check (marker_name name) "Invalid marker.";
        if kind = "BEGIN" then (
          check
            (!active = None && not (List.mem name !seen))
            "Duplicate or nested markers.";
          seen := name :: !seen;
          active := Some name;
          if name = marker then start := Some (next, if cr then "\r\n" else "\n"))
        else (
          check (!active = Some name) "Mismatched markers.";
          active := None;
          if name = marker then finish := Some !offset))
      else if !active = Some marker then no_markers raw;
      offset := next)
    (String.split_on_char '\n' document);
  match (!start, !finish, !active) with
  | Some (i, nl), Some j, None ->
      let block = String.concat nl (String.split_on_char '\n' generated) in
      ( String.sub document 0 i ^ block
        ^ String.sub document j (String.length document - j),
        String.length block )
  | _ -> raise (Contract_error "Missing or unclosed reference marker.")

let update ?(host = Host.unix) ?commands ?(max_bytes = 1048576) ~mode ~path ~marker cli =
  natural max_bytes;
  let generated = render ?commands cli in
  let validation = validate ~host ?commands cli in
  if validation.findings <> [] then
    { validation; changed = false; generated_bytes = 0; document_bytes = 0; max_bytes }
  else
    let path = host.canonical path in
    let original = Host.read host ~max_bytes path in
    let content, generated_bytes = replace marker generated original in
    let document_bytes = String.length content in
    check (document_bytes <= max_bytes)
      (Printf.sprintf "Reference is %d bytes with a %d-byte generated block. Limit is %d."
         document_bytes generated_bytes max_bytes);
    let changed = content <> original in
    (* Local delta. The Unix publisher makes new files private, so a host that
       keeps it uses the same publisher with the existing permission bits. *)
    if mode = `Write && changed then
      if host.publish == Host.unix.Host.publish then Host.rewrite path content
      else host.publish ~replace:true path content;
    { validation; changed; generated_bytes; document_bytes; max_bytes }
