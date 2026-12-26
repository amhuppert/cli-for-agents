open Protocol
open Command
open Response

(* Local delta. Delivery selects the bytes and metadata. [Publication] owns
   the directory, path and write decisions. *)
let request r format out (attempted : attempt) budget =
  let explicit = out <> None in
  match r.binary with
  | Some b ->
      {
        Publication.content = b.bytes;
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
      let contains = if Option.is_some data then "data" else "response" in
      let reason =
        if explicit then "explicit_out"
        else if attempted.length > budget then "stdout_budget_exceeded"
        else "diagnostics_exceeded"
      in
      if as_text then
        {
          Publication.content =
            (if explicit then r.primary ^ "\n" else (to_result attempted).stdout);
          format = "text";
          mime = "text/plain; charset=utf-8";
          name = "response.txt";
          reason;
          contains;
        }
      else
        (* Local delta. A checked export uses its verified bytes. A complete save
           reuses the attempted JSON stream. A text failure saves its whole envelope
           with the same writer. *)
        let content =
          match (data, attempted.printed) with
          | Some { ecma = Some t; _ }, _ -> Ecma.bytes t ^ "\n"
          | Some d, _ -> compact d.body ^ "\n"
          | None, Serialized stream -> stream
          | None, (Lines _ | Composed _) -> serialize r attempted.sent ^ "\n"
        in
        {
          Publication.content;
          format = "json";
          mime = "application/json";
          name = "response.json";
          reason;
          contains;
        }

let receipt manifest summary spill = Saved { manifest; summary; spill }
let omitted = json (obj [ ("omitted", `Bool true) ])

(* Local delta. JavaScript [trimStart]: leading white space and line
   terminators as [Protocol.space] lists them. *)
let trim_start s =
  let rec skip i =
    if i >= String.length s then i
    else
      let d = String.get_utf_8_uchar s i in
      if Uchar.utf_decode_is_valid d && space (Uchar.to_int (Uchar.utf_decode_uchar d))
      then skip (i + Uchar.utf_decode_length d)
      else i
  in
  let i = skip 0 in
  String.sub s i (String.length s - i)

(* Local delta. The pure excerpt fitter. Body lines
   are valid UTF-8, so a cut starts at the room's byte position and moves
   inward past at most three continuation bytes to a scalar boundary. *)
let ellipsis = "\u{2026}"

let inward s i step =
  let rec go i n =
    if n < 3 && i > 0 && i < String.length s && Char.code s.[i] land 0xc0 = 0x80 then
      go (i + step) (n + 1)
    else i
  in
  go i 0

let prefix s room = String.sub s 0 (inward s (min room (String.length s)) (-1))

let suffix s room =
  let len = String.length s in
  let i = inward s (max 0 (len - room)) 1 in
  String.sub s i (len - i)

(* [ordered] starts at the selected end. Returns the kept lines in display
   order, the original bytes they account for including each LF, and whether
   the only kept line is a cut fragment. A fragment accounts for its retained
   bytes and LF, not the new ellipsis. *)
let fit ordered ~tail max_bytes max_lines =
  let rec take acc used count = function
    | line :: rest when count < max_lines && used + String.length line + 1 <= max_bytes ->
        take (line :: acc) (used + String.length line + 1) (count + 1) rest
    | _ -> (acc, used)
  in
  match take [] 0 0 ordered with
  | [], _ -> (
      let room = max_bytes - 1 - String.length ellipsis in
      match ordered with
      | first :: _ when max_lines >= 1 && room > 0 ->
          let portion = if tail then suffix first room else prefix first room in
          if portion = "" then ([], 0, false)
          else
            ( [ (if tail then ellipsis ^ portion else portion ^ ellipsis) ],
              String.length portion + 1,
              true )
      | _ -> ([], 0, false))
  | acc, used -> ((if tail then acc else List.rev acc), used, false)

(* One fact per code in first occurrence order. *)
let collapse failures =
  List.fold_left
    (fun kept ((k : error_kind), _) ->
      if List.exists (fun ((j : error_kind), _) -> j.code = k.code) kept then kept
      else kept @ [ (k, "Omitted.") ])
    [] failures

let rec last = function [ x ] -> x | _ :: xs -> last xs | [] -> invalid_arg "last"

(* Local delta. A fitting inline reply needs no storage.
   Otherwise at most one publication, then a binary receipt, then the five
   compact choices from the original facts. [level] says
   that a non-validation invocation selected an artifact-eligible level. *)
let finalize ~host ~cancel ~format ~budget ~policy ~out ~level ~failure_detail r attempted
    =
  let n = attempted.length in
  let diagnostics = detail_overflow ~failure_detail r attempted in
  let finish a =
    check (a.length <= budget) "Mandatory response exceeds its reservation.";
    to_result a
  in
  if r.binary = None && out = None && n <= budget && not diagnostics then
    to_result attempted
  else
    (* Local delta. An automatic overflow without a policy only discloses the
       omission. Explicit and binary requests require storage. *)
    let saved, failure =
      if policy = Ok None && out = None && r.binary = None then (None, None)
      else
        let artifact = request r format out attempted budget in
        match Publication.publish host cancel policy out artifact with
        | Ok manifest -> (Some (manifest, artifact), None)
        | Error f -> (None, Some f)
    in
    let manifest = Option.map fst saved and artifact = Option.map snd saved in
    (* The original payload slot with the actual summary. The artifact line
       joins the primary, then leading white space goes. *)
    let receipt_reply =
      match (manifest, r.binary, r.payload) with
      | Some m, Some _, Some (Inline summary) when not diagnostics ->
          let primary = trim_start (r.primary ^ "\nartifact: " ^ compact m) in
          let a =
            attempt format { r with primary; payload = Some (receipt m summary None) }
          in
          if a.length <= budget then Some a else None
      | _ -> None
    in
    match receipt_reply with
    | Some a -> to_result a
    | None -> (
        let spill =
          match artifact with
          | Some a when a.Publication.reason = "stdout_budget_exceeded" ->
              Some
                (obj
                   [
                     ("format", str (if format = Json then "json" else "text"));
                     ("inlineBytes", `Int n);
                     ("maxBytes", `Int budget);
                   ])
          | _ -> None
        in
        let complete =
          match artifact with
          | Some a -> a.Publication.contains = "response"
          | None -> false
        in
        let unavailable =
          issue output.code "Optional response detail omitted; no artifact available."
        in
        let omission =
          issue output.code
            (if manifest = None then
               "Optional detail and repeated secondary diagnostics omitted."
             else "Optional diagnostics omitted inline.")
        in
        let listed = r.secondary @ Option.to_list failure in
        let project (hint, reduce, keep_message) =
          let payload =
            Some
              (match manifest with
              | Some m -> receipt m omitted spill
              | None -> Inline omitted)
          in
          let base = { r with primary = ""; payload; binary = None } in
          let failed =
            match (r.error, failure) with
            | Some e, _ -> Some (false, e, listed)
            | None, Some (k, why) ->
                Some (true, error ~why k "Artifact delivery failed.", [])
            | None, None -> None
          in
          let guidance created =
            let kept = hint && r.guidance.instruction = None && not created in
            { r.guidance with hint = (if kept then r.guidance.hint else None) }
          in
          match failed with
          | None ->
              let issues =
                match manifest with
                | None -> [ unavailable ]
                | Some _ when not reduce -> r.issues
                | Some _ -> if complete then [] else [ omission ]
              in
              {
                base with
                issues;
                secondary = [];
                guidance = guidance false;
                form = Compact { created = false; listed = true };
              }
          | Some (created, (e : error), failures) ->
              let secondary =
                if reduce || (diagnostics && List.length failures > Limits.detail_lines)
                then collapse failures
                else failures
              in
              let issues, shown =
                if not keep_message then ([], false)
                else if (not reduce) && not diagnostics then
                  ((if manifest = None then [ unavailable ] else r.issues), true)
                else if complete then ([], false)
                else ([ omission ], true)
              in
              let message =
                if keep_message then e.message else "Primary diagnostic detail omitted."
              in
              {
                base with
                error = Some { e with details = None; message };
                issues;
                secondary;
                guidance = guidance created;
                form = Compact { created; listed = shown };
              }
        in
        let compacts =
          List.map project
            [
              (true, false, true);
              (* One hint line goes before every issue does. *)
              (false, false, true);
              (true, true, true);
              (false, true, true);
              (false, true, false);
            ]
        in
        match format with
        | Json ->
            let rec pick = function
              | [] -> invalid_arg "pick"
              | [ p ] -> attempt Json p
              | p :: rest ->
                  let a = attempt Json p in
                  if a.length <= budget then a else pick rest
            in
            finish (pick compacts)
        | Text -> (
            (* A default selection keeps an excerpt
               for a pipeline, including planned whole-record output. *)
            let excerpt =
              r.error <> None || ((not level) && out = None && r.binary = None)
            in
            let body, body_lines, body_bytes =
              match attempted.printed with
              | Lines t when excerpt -> (t.body, t.body_lines, t.body_bytes)
              | _ -> ([], 0, 0)
            in
            let tail = r.error = None && r.presentation = Outcome in
            let ordered = if tail then List.rev body else body in
            let max_lines, max_bytes =
              if r.error = None then (max_int, max_int) else detail_limits failure_detail
            in
            let source_issues = if r.error = None then r.issues else [] in
            let plural k word =
              Printf.sprintf "%d %s%s" k word (if k = 1 then "" else "s")
            in
            (* Only a response artifact holds what text omitted. *)
            let saved_as =
              match artifact with
              | Some a when a.Publication.contains = "response" ->
                  "the complete response is saved as "
                  ^ (if a.Publication.format = "text" then "text" else "JSON")
                  ^ " in the artifact"
              | Some _ ->
                  "the omitted part is not saved; the artifact holds the requested export"
              | None -> "the complete response could not be saved"
            in
            let pointer =
              match (spill, artifact) with
              | Some _, Some a ->
                  Some
                    (Printf.sprintf
                       "notice: inline text output of %d bytes exceeds the %d-byte \
                        budget; full response saved as %s in the artifact."
                       n budget
                       (if a.Publication.format = "text" then "text" else "JSON"))
              | _, Some a when a.Publication.reason = "diagnostics_exceeded" ->
                  Some
                    "notice: diagnostic detail exceeds the inline limit; full response \
                     in artifact."
              | _ -> None
            in
            let artifact_line =
              match manifest with Some m -> [ "artifact: " ^ compact m ] | None -> []
            in
            let compose (p : response) short =
              let ok = p.error = None in
              let dropped =
                (if source_issues <> [] && not (ok && p.issues = source_issues) then
                   [ plural (List.length source_issues) "issue" ^ " omitted" ]
                 else [])
                @ (if r.guidance.hint <> None && p.guidance.hint = None then
                     [ "hint omitted" ]
                   else [])
                @ (if (not excerpt) && r.binary <> None && r.primary <> "" then
                     [ "summary omitted" ]
                   else [])
                @
                (* Delivery appends its own failure. Collapsing either list is
                   an omission. *)
                match (r.error, p.error) with
                | Some (source : error), Some (shown : error) ->
                    (if p.secondary <> listed then
                       [ "secondary failures collapsed by code" ]
                     else [])
                    @
                    if shown.message <> source.message then [ "error message omitted" ]
                    else []
                | _ -> []
              in
              (* Printed issues and those a notice covers stay out of the frame
                 only. The selected envelope keeps them. *)
              let noticed = excerpt || dropped <> [] in
              let frame =
                if ok then
                  if noticed && p.issues <> source_issues then { p with issues = [] }
                  else p
                else if r.error = None && not noticed then p
                else { p with issues = [] }
              in
              let lead, frame_body, trail =
                match sections ~short frame with
                | Lines t -> (t.lead, t.body, t.trail)
                | Serialized _ | Composed _ -> ([], [], [])
              in
              let partial kept fragment omitted cut =
                let shown =
                  if not cut then []
                  else if kept = 0 then
                    [
                      Printf.sprintf "%s omitted (%d bytes)" (plural body_lines "line")
                        omitted;
                    ]
                  else
                    [
                      Printf.sprintf "showing the %s %d of %d lines%s (%d bytes omitted)"
                        (if tail then "last" else "first")
                        kept body_lines
                        (if fragment then
                           Printf.sprintf ", the %s one cut"
                             (if tail then "first" else "last")
                         else "")
                        omitted;
                    ]
                in
                "notice: partial output: "
                ^ String.concat "; " (shown @ dropped)
                ^ "; " ^ saved_as ^ "."
              in
              (* The notice brackets kept lines, first on success and after a
                 failure's lead. With none kept it appears once. Without an
                 excerpt the pointer stays. *)
              let lay kept kept_bytes notice bracket =
                let opening = Option.to_list notice in
                let closing =
                  if (not excerpt) || notice = None then Option.to_list pointer
                  else if bracket then opening
                  else []
                in
                let fixed =
                  line_bytes opening + line_bytes lead + line_bytes frame_body
                  + line_bytes closing + line_bytes artifact_line + line_bytes trail
                in
                let groups =
                  if ok then
                    [ opening; lead; kept; frame_body; closing; artifact_line; trail ]
                  else [ lead; opening; kept; frame_body; closing; artifact_line; trail ]
                in
                (groups, fixed + kept_bytes)
              in
              let whole =
                if body_lines <= max_lines && body_bytes <= max_bytes then
                  let notice =
                    if dropped = [] then None else Some (partial body_lines false 0 false)
                  in
                  let ((_, length) as x) = lay body body_bytes notice (body <> []) in
                  if length <= budget then Some x else None
                else None
              in
              match whole with
              | Some x -> x
              | None ->
                  (* Room for the frame and the widest pair of notices. *)
                  let _, widest =
                    lay [] 0
                      (Some (partial body_lines true body_bytes (body_lines > 0)))
                      true
                  in
                  let kept, used, fragment =
                    fit ordered ~tail (max 0 (min (budget - widest) max_bytes)) max_lines
                  in
                  let count = List.length kept in
                  let cut = count < body_lines || fragment in
                  let notice =
                    if cut || dropped <> [] then
                      Some (partial count fragment (body_bytes - used) cut)
                    else None
                  in
                  let printed = used + if fragment then String.length ellipsis else 0 in
                  lay kept printed notice (kept <> [])
            in
            (* Shell references before compact argv, for each choice in order. *)
            let rec choose = function
              | [] -> None
              | p :: rest -> (
                  let fits short =
                    let groups, length = compose p short in
                    if length <= budget then Some (composed p groups length) else None
                  in
                  match fits false with
                  | Some a -> Some a
                  | None -> (
                      match fits true with Some a -> Some a | None -> choose rest))
            in
            match choose compacts with
            | Some a -> to_result a
            (* JSON is the lossless emergency text when escaped prose expands
               beyond the reservation. *)
            | None -> finish (attempt ~emergency:true Text (last compacts))))

(* Local delta. The finalized result with its single attempted inline byte
   count, which [Runtime] reads for the spill notification. [failure_detail] is
   the resolved command's allowance, if any. *)
let deliver ~host ~cancel ~format ~budget ~policy ~out ~level ~failure_detail r =
  let attempted = attempt format r in
  ( finalize ~host ~cancel ~format ~budget ~policy ~out ~level ~failure_detail r attempted,
    attempted.length )
