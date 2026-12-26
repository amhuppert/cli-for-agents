open Protocol

(* The larger of the two forms delivery could print for [d], without the
   envelope and guidance around it. *)
let size_of (d : Command.data) =
  let json =
    match d.ecma with Some t -> String.length (Ecma.bytes t) | None -> size d.body
  in
  max json (Response.printed_text_bytes (Response.rendered d))

let elision index value reveal =
  let reveal = invocation_json reveal in
  check
    (size reveal <= Limits.references)
    (Printf.sprintf "A page row's detail read exceeds %d serialized bytes."
       Limits.references);
  obj
    [
      ("elided", `Bool true);
      ("sourceIndex", `Int index);
      ("bytes", `Int (size value));
      ("reveal", reveal);
    ]

let page ?(budget = Limits.default_output) ?total ?respond ~more ~reveal ~detail encode
    items =
  check
    (safe_int budget && budget >= Limits.minimum_output)
    (Printf.sprintf "Page budget must be at least %d bytes." Limits.minimum_output);
  let room = budget - Limits.page_reserve in
  let structural v = Command.structural (Ecma.encode v) in
  let render = Option.value ~default:structural respond in
  let fits v = size_of (render v) <= room in
  let require_fit v =
    check
      (respond = None || fits v)
      "Page response cannot fit the output budget with its envelope reserve.";
    v
  in
  let source = Array.of_list items in
  let candidates = Array.map encode source in
  Array.iter check_json candidates;
  let n = Array.length candidates in
  let rows = Array.copy candidates and elided = Array.make n false in
  let elide i =
    rows.(i) <- elision i candidates.(i) (detail source.(i));
    elided.(i) <- true
  in
  let prefix k = Array.to_list (Array.sub rows 0 k) in
  (* A continuation exists only for a real cut: rows remain, or the dataset continues. *)
  let build k =
    let more = if more || k < n then Some (reveal k) else None in
    page ?total ?more (prefix k)
  in
  let alone rows = fits (page_json ?total rows) in
  (* Rows alone grow monotonically: bisect on them for the most rows that could fit. *)
  let rec bisect low high =
    if low >= high then low
    else
      let middle = (low + high + 1) / 2 in
      if alone (prefix middle) then bisect middle high else bisect low (middle - 1)
  in
  (* A row that stops the growth and cannot fit even alone stands in as an elision,
     and growth resumes. *)
  let rec grow from =
    let k = bisect from n in
    if k >= n || elided.(k) || alone [ candidates.(k) ] then k
    else (
      elide k;
      grow k)
  in
  (* A continuation's size varies by cut: step down to the first actual page that fits. *)
  let rec step k =
    if k < 1 then None
    else
      let candidate = build k in
      if fits candidate then Some candidate else step (k - 1)
  in
  let rec attempt retry =
    match step (max (grow 0) 1) with
    | Some page -> page
    | None when retry && not elided.(0) ->
        (* Try eliding the first row when it cannot fit beside its continuation. The
           terminal page may now fit, so growth restarts once. *)
        elide 0;
        attempt false
    | None -> require_fit (build 1)
  in
  (* No candidate rows is a terminal page: a continuation could never advance. *)
  if n = 0 then require_fit (Protocol.page ?total [])
  else
    let whole = if more then None else Some (build n) in
    match whole with Some page when fits page -> page | _ -> attempt true
