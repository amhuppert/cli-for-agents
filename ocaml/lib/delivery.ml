open Protocol
open Command
open Response

type artifact = {
  content : string;
  format : string;
  mime : string;
  name : string;
  reason : string;
  contains : string;
}

exception Publication_failed of string

let publish (host : Host.t) cancel policy out a =
  let failure why = raise (Publication_failed why) in
  let root = ref None in
  try
    Host.check_cancelled cancel;
    let p =
      match policy with
      | Ok (Some p) -> p
      | Ok None -> failure "Artifact policy unavailable."
      | Error why -> failure why
    in
    root := Some p.directory;
    let dir = host.canonical p.directory
    and forbidden = List.map host.canonical p.forbidden_roots in
    let allowed path =
      if List.exists (fun r -> Host.within r path) forbidden then
        failure "Path is inside a forbidden root."
    in
    allowed dir;
    Host.check_cancelled cancel;
    host.ensure dir;
    let sha = hash a.content in
    let target = Option.value ~default:(sha ^ "-" ^ a.name) out in
    let dest =
      host.canonical
        (if Filename.is_relative target then Filename.concat dir target else target)
    in
    if dest = dir || not (Host.within dir dest) then
      failure "Destination must be inside the artifact directory.";
    allowed dest;
    if host.kind (Filename.dirname dest) <> Host.Directory then
      failure
        "Destination parent does not exist. Choose a bare filename or create its parent.";
    text dest;
    let manifest =
      obj
        [
          ("path", str dest);
          ("format", str a.format);
          ("mediaType", str a.mime);
          ("bytes", `Int (String.length a.content));
          ("sha256", str sha);
          ("reason", str a.reason);
          ("contains", str a.contains);
        ]
    in
    if size manifest > Limits.manifest then
      failure "Artifact manifest exceeds its protocol byte limit.";
    Host.check_cancelled cancel;
    host.publish ~replace:false dest a.content;
    Ok manifest
  with exn ->
    let reason =
      match exn with
      | Publication_failed s -> s
      | Contract_error _ -> "Invalid artifact policy or path."
      | Host.Collision -> "Destination exists with different bytes."
      | Unix.Unix_error ((Unix.EACCES | Unix.EPERM), _, _) -> "OS denied access."
      | Unix.Unix_error (Unix.ENOSPC, _, _) -> "Filesystem is out of space."
      | Unix.Unix_error (Unix.ENOTDIR, _, _) -> "A path component is not a directory."
      | Unix.Unix_error (Unix.ELOOP, _, _) -> "Could not resolve path through symlinks."
      | _ -> "Artifact storage unavailable."
    in
    let paths = List.filter_map Fun.id [ !root; out ] in
    let why = bounded (reason ^ " Paths: " ^ compact (strings paths)) reason in
    if cancel () then Error (cancelled, cancelled.description) else Error (output, why)

let request r format out attempted budget =
  let explicit = out <> None in
  match r.binary with
  | Some b ->
      {
        content = b.bytes;
        format = "binary";
        mime = b.mime;
        name = b.basename;
        reason = (if explicit then "explicit_out" else "binary_request");
        contains = "binary";
      }
  | None ->
      let as_text = format = Text && r.error = None in
      let data =
        match r.payload with
        | Some (Inline body) when explicit && (format = Json || as_text) -> Some body
        | _ -> None
      in
      let contains = if data <> None then "data" else "response" in
      let reason =
        if explicit then "explicit_out"
        else if measured attempted > budget then "stdout_budget_exceeded"
        else "diagnostics_exceeded"
      in
      if as_text then
        {
          content = (if explicit then r.primary ^ "\n" else attempted.stdout);
          format = "text";
          mime = "text/plain; charset=utf-8";
          name = "response.txt";
          reason;
          contains;
        }
      else
        {
          content = compact (Option.value ~default:attempted.envelope data) ^ "\n";
          format = "json";
          mime = "application/json";
          name = "response.json";
          reason;
          contains;
        }

let receipt manifest summary spill = Saved { manifest; summary; spill }
let omitted = obj [ ("omitted", `Bool true) ]

let omission_issue =
  issue output.code "Optional response detail omitted. No complete artifact available."

let fit format budget response =
  let project r =
    let result = render format r in
    if measured result <= budget || format = Json then result
    else
      let short = render ~short:true format r in
      if measured short <= budget then short else render ~emergency:true format r
  in
  let result = project response in
  if measured result <= budget then result
  else
    let condensed =
      List.sort_uniq (fun (a, _) (b, _) -> compare a.code b.code) response.secondary
      |> List.map (fun (k, _) -> (k, "Omitted."))
    in
    let r = { response with issues = []; secondary = condensed } in
    let small = project r in
    if measured small <= budget then small
    else
      let minimal =
        project
          {
            r with
            error =
              Option.map
                (fun e -> { e with message = "Primary diagnostic detail omitted." })
                r.error;
          }
      in
      check (measured minimal <= budget) "Mandatory response exceeds its reservation.";
      minimal

let deliver ~host ~cancel ~format ~budget ~policy ~out r =
  let attempted = render format r in
  let n = measured attempted in
  let diagnostics = format = Text && excess_detail r in
  if r.binary = None && out = None && n <= budget && not diagnostics then attempted
  else
    let artifact = request r format out attempted budget in
    let result = publish host cancel policy out artifact in
    let compacted ~primary ~payload ~error ~secondary ~issues =
      fit format budget
        {
          r with
          primary;
          payload = Some payload;
          error = Option.map (fun e -> { e with details = None }) error;
          secondary;
          issues;
          guidance = { r.guidance with hint = None };
        }
    in
    match result with
    | Error (k, why) ->
        let error, secondary =
          match r.error with
          | Some _ -> (r.error, r.secondary @ [ (k, why) ])
          | None when policy = Ok None && out = None && r.binary = None -> (None, [])
          | None -> (Some (error ~why k "Artifact delivery failed."), [])
        in
        compacted ~primary:"" ~payload:(Inline omitted) ~error ~secondary
          ~issues:[ omission_issue ]
    | Ok manifest -> (
        let line = "artifact: " ^ compact manifest in
        let binary =
          match (r.binary, r.payload) with
          | Some _, Some (Inline summary) when not diagnostics ->
              Some
                (render format
                   {
                     r with
                     primary = (if r.primary = "" then line else r.primary ^ "\n" ^ line);
                     payload = Some (receipt manifest summary None);
                   })
          | _ -> None
        in
        match binary with
        | Some x when measured x <= budget -> x
        | _ ->
            let spill, notice =
              match artifact.reason with
              | "stdout_budget_exceeded" ->
                  let f = if format = Json then "json" else "text" in
                  ( Some
                      (obj
                         [
                           ("format", str f);
                           ("inlineBytes", `Int n);
                           ("maxBytes", `Int budget);
                         ]),
                    Printf.sprintf
                      "notice: inline %s output of %d bytes exceeds the %d-byte budget; \
                       full response saved as %s in the artifact.\n"
                      (if format = Json then "JSON" else "text")
                      n budget
                      (if artifact.format = "json" then "JSON" else "text") )
              | "diagnostics_exceeded" ->
                  ( None,
                    "notice: diagnostic detail exceeds the inline limit; full response \
                     in artifact.\n" )
              | _ -> (None, "")
            in
            compacted ~primary:(notice ^ line)
              ~payload:(receipt manifest omitted spill)
              ~error:r.error ~secondary:r.secondary
              ~issues:(if diagnostics then [] else r.issues))
