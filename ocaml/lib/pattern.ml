open Protocol

(* The portable ECMAScript subset in src/internal/input-model.ts consists of
   independent character atoms. Map each input scalar to one Str byte so a dot
   or negated class never splits UTF-8. Only printable ASCII can occur literally.
   Remapping line breaks also gives ^ and $ their non-multiline meaning. *)
let subject s =
  let b = Buffer.create (String.length s) in
  fold_utf8
    (fun () n ->
      let c =
        match n with
        | 10 | 13 | 0x2028 | 0x2029 -> '\001'
        | n when n >= 32 && n < 127 -> Char.chr n
        | n when space n -> '\002'
        | _ -> '\003'
      in
      Buffer.add_char b c)
    () s;
  Buffer.contents b

let invalid () = raise (Contract_error "Invalid or unsupported pattern.")

let escaped = function
  | 'd' -> "[0-9]"
  | 'D' -> "[^0-9]"
  | 'w' -> "[A-Za-z0-9_]"
  | 'W' -> "[^A-Za-z0-9_]"
  | 's' -> "[ \001\002]"
  | 'S' -> "[^ \001\002]"
  | c when String.contains {|^$.*+?()[]{}|\/|} c -> Str.quote (String.make 1 c)
  | _ -> invalid ()

let count s =
  match int_of_string_opt s with
  | Some n when n > 0 && n <= 255 && string_of_int n = s -> n
  | _ -> invalid ()

let compile source =
  let n = String.length source in
  if String.exists (fun c -> c < ' ' || c > '~') source then invalid ();
  let b = Buffer.create n in
  let add = Buffer.add_string b in
  let at i c = i < n && source.[i] = c in
  let closing i c =
    match String.index_from_opt source i c with Some j -> j | None -> invalid ()
  in
  let character_class i =
    let start = if at (i + 1) '^' then i + 2 else i + 1 in
    let stop = closing start ']' in
    let rec ranges j =
      if j + 2 < stop && at (j + 1) '-' then (
        if source.[j] > source.[j + 2] then invalid ();
        ranges (j + 3))
      else if j < stop then ranges (j + 1)
    in
    let members = String.sub source start (stop - start) in
    if members = "" || String.contains members '\\' || String.contains members '[' then
      invalid ();
    ranges start;
    (String.sub source i (stop + 1 - i), stop + 1)
  in
  let repeat atom i =
    let stop = closing (i + 1) '}' in
    let bounds = String.sub source (i + 1) (stop - i - 1) in
    let lo, hi =
      match String.split_on_char ',' bounds with
      | [ a ] -> (count a, Some (count a))
      | [ a; "" ] -> (count a, None)
      | [ a; b ] -> (count a, Some (count b))
      | _ -> invalid ()
    in
    for _ = 1 to lo do
      add atom
    done;
    (match hi with
    | None -> add "+"
    | Some hi ->
        if lo > hi then invalid ();
        (* Nest the optional suffixes. Independent optionals would try a
           combinatorial number of ways to match the very same prefix. *)
        for _ = lo + 1 to hi do
          add {|\(|};
          add atom
        done;
        for _ = lo + 1 to hi do
          add {|\)?|}
        done);
    stop + 1
  in
  let rec scan i =
    if i = n then ()
    else if i = n - 1 && at i '$' then add "$"
    else
      let atom, j =
        match source.[i] with
        | '[' -> character_class i
        | '\\' when i + 1 < n -> (escaped source.[i + 1], i + 2)
        | '.' -> ("[^\001]", i + 1)
        | c when String.contains {|\^$*+?()[]{}||} c -> invalid ()
        | c -> (String.make 1 c, i + 1)
      in
      if at j '{' then scan (repeat atom j)
      else (
        add atom;
        if j < n && String.contains "?*+" source.[j] then (
          Buffer.add_char b source.[j];
          scan (j + 1))
        else scan j)
  in
  if at 0 '^' then (
    add "^";
    scan 1)
  else scan 0;
  let re = try Str.regexp (Buffer.contents b) with Failure _ -> invalid () in
  fun s ->
    match Str.search_forward re (subject s) 0 with
    | _ -> true
    | exception Not_found -> false
