open Protocol

(* Local delta. One private operation prepares the artifact directory and
   decides where the supplied bytes may go. Delivery keeps the choice to publish, fitting and the
   primary failure. *)

type artifact = {
  content : string;
  format : string;
  mime : string;
  name : string;
  reason : string;
  contains : string;
}

exception Refusal of error_kind * string

let generic = "Artifact delivery failed; optional detail omitted."

let policy_error configured cause =
  Refusal
    ( output,
      Path_reason.reason
        (fun q -> "Artifact directory " ^ q configured ^ " " ^ cause)
        ~bare:("Artifact directory " ^ cause)
        ~overflow:
          ("Artifact directory " ^ cause ^ " Its path exceeds the diagnostic limit.") )

let write_error dest dir cause =
  Refusal
    ( output,
      Path_reason.reason
        (fun q ->
          "Artifact delivery failed for " ^ q dest ^ " (artifact directory " ^ q dir
          ^ "): " ^ cause)
        ~bare:("Artifact delivery failed: " ^ cause)
        ~overflow:
          ("Artifact delivery failed: " ^ cause
         ^ " Destination and artifact directory paths exceed the diagnostic limit.") )

let host_cause = function
  | Unix.Unix_error (Unix.ENOTDIR, _, _) -> "has an ancestor that is not a directory."
  | Unix.Unix_error (Unix.EEXIST, _, _) -> "is a file, not a directory."
  | Unix.Unix_error ((Unix.EACCES | Unix.EPERM), _, _) ->
      "could not be accessed; the OS denied permission."
  | Unix.Unix_error (Unix.ENOSPC, _, _) ->
      "could not be created; the filesystem has no space."
  | _ -> "could not be created or inspected; check permissions and available space."

(* Each host stage checks cancellation first. Cancellation, including a host
   failure while cancelled, outranks every cause except an explicit refusal. *)
let prepare (host : Host.t) cancel (p : policy) =
  let refuse cause = raise (policy_error p.directory cause) in
  let step f cause =
    Host.check_cancelled cancel;
    try f () with e when not (cancel ()) -> refuse (cause e)
  in
  try
    let dir =
      Host.trim
        (step
           (fun () -> host.canonical p.directory)
           (function
             | Unix.Unix_error (Unix.ENOTDIR, _, _) as e -> host_cause e
             | _ -> "could not be resolved; check its path and symlinks."))
    in
    let forbidden =
      step
        (fun () -> List.map host.canonical p.forbidden_roots)
        (fun _ -> "could not be checked; a forbidden root could not be resolved.")
    in
    if List.exists (fun root -> Host.within root dir) forbidden then
      refuse "is inside a forbidden root.";
    let kind () = step (fun () -> host.kind dir) host_cause in
    (match kind () with
    | Host.Directory -> ()
    | File -> refuse "is a file, not a directory."
    | Missing ->
        step (fun () -> host.ensure dir) host_cause;
        if kind () <> Host.Directory then refuse (host_cause Exit)
    | Other -> refuse (host_cause Exit));
    (dir, forbidden)
  with
  | Refusal _ as e -> raise e
  | _ when cancel () ->
      raise (Refusal (cancelled, "Artifact directory preparation was cancelled."))

(* Displayed only when the target cannot be resolved. *)
let lexical path =
  let parts =
    List.fold_left
      (fun acc part ->
        match (part, acc) with
        | ("" | "."), _ -> acc
        | "..", _ :: rest -> rest
        | "..", [] -> []
        | _ -> part :: acc)
      []
      (String.split_on_char '/' path)
  in
  "/" ^ String.concat "/" (List.rev parts)

let reserved name =
  String.length name > 64
  && name.[64] = '-'
  && String.for_all
       (function '0' .. '9' | 'a' .. 'f' -> true | _ -> false)
       (String.sub name 0 64)

let publish (host : Host.t) cancel policy out a =
  let fail why = raise (Refusal (output, why)) in
  try
    let p =
      match policy with
      | Ok (Some p) -> p
      | Ok None ->
          fail
            "Artifact policy is unavailable because the command did not reach policy \
             collection."
      | Error why -> fail why
    in
    (try List.iter text (p.directory :: p.forbidden_roots)
     with Contract_error _ ->
       fail
         "Artifact policy is invalid; expected a directory path and forbidden root paths.");
    let dir, forbidden = prepare host cancel p in
    (try Option.iter text out with Contract_error _ -> fail generic);
    if cancel () then fail generic;
    let sha = hash a.content in
    let target =
      match out with
      | None -> dir ^ "/" ^ sha ^ "-" ^ a.name
      | Some o -> if Filename.is_relative o then dir ^ "/" ^ o else o
    in
    let refuse dest cause = raise (write_error dest dir cause) in
    let dest =
      try host.canonical target
      with _ -> refuse (lexical target) "destination path could not be resolved."
    in
    if dest = dir || not (Host.within dir dest) then
      refuse dest
        "destination is outside the artifact directory. --out writes only inside it, so \
         an export can never replace a project file; pass a bare filename or a path \
         under that directory.";
    if List.exists (fun root -> Host.within root dest) forbidden then
      refuse dest
        "destination is inside a forbidden root, which keeps exports out of application \
         data; choose another path inside the artifact directory.";
    let parent =
      try host.kind (Filename.dirname dest)
      with _ ->
        refuse dest "parent directory could not be inspected; check access permissions."
    in
    if parent <> Host.Directory then
      refuse dest
        "parent directory does not exist; create it or pass a bare filename to --out.";
    (* A content-addressed name is what an earlier receipt describes. *)
    if out <> None && reserved (Filename.basename dest) then
      refuse dest
        "destination is a content-addressed artifact that an earlier receipt describes; \
         choose another name.";
    (try text dest
     with Contract_error _ ->
       refuse dest
         "destination path contains characters a receipt cannot report; choose another \
          name.");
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
      refuse dest "artifact manifest exceeds its protocol byte limit.";
    if cancel () then fail generic;
    (* Only a caller-named export replaces. A completed write stands even if
       cancellation arrives while it settles. *)
    (try host.publish ~replace:(out <> None) dest a.content
     with e ->
       refuse dest
         (match e with
         | Unix.Unix_error (Unix.EISDIR, _, _) ->
             "destination names a directory; name a file inside it."
         | Host.Collision when out = None ->
             "content-addressed name collision: a different file already holds this \
              name; inspect the artifact directory."
         | Host.Collision ->
             "destination exists and is not a regular file; choose another name."
         | Unix.Unix_error ((Unix.EACCES | Unix.EPERM), _, _) ->
             "OS denied write access to the destination or its parent."
         | Unix.Unix_error (Unix.ENOSPC, _, _) ->
             "filesystem has no space for the artifact."
         | _ ->
             "filesystem write failed; inspect directory permissions and available space."));
    Ok manifest
  with
  | Refusal (k, why) -> Error (k, why)
  | _ -> Error (output, generic)
