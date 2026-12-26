open Protocol

(* Local delta. Private reasons that quote paths, shared by publication and
   input reads. *)

let wtf8 u =
  String.init 3 (function
    | 0 -> Char.chr (0xe0 lor (u lsr 12))
    | 1 -> Char.chr (0x80 lor ((u lsr 6) land 0x3f))
    | _ -> Char.chr (0x80 lor (u land 0x3f)))

(* Keep [n] UTF-16 units from the start of [scalars], reversed. Half of a cut
   pair becomes one isolated unit, which the checked writer escapes. *)
let units n half scalars =
  let rec go n acc = function
    | (s, u) :: rest when n > 0 ->
        if u < 0x10000 then go (n - 1) (s :: acc) rest
        else if n > 1 then go (n - 2) (s :: acc) rest
        else half u :: acc
    | _ -> acc
  in
  go n [] scalars

(* A path longer than 80 UTF-16 units keeps the first 40 and the last 39. *)
let shorten p =
  let rec decode i acc =
    if i = String.length p then List.rev acc
    else
      let d = String.get_utf_8_uchar p i in
      let n = Uchar.utf_decode_length d in
      decode (i + n) ((String.sub p i n, Uchar.to_int (Uchar.utf_decode_uchar d)) :: acc)
  in
  let scalars = decode 0 [] in
  if List.fold_left (fun a (_, u) -> if u < 0x10000 then a + 1 else a + 2) 0 scalars <= 80
  then p
  else
    let high u = wtf8 (0xd800 lor ((u - 0x10000) lsr 10))
    and low u = wtf8 (0xdc00 lor ((u - 0x10000) land 0x3ff)) in
    String.concat "" (List.rev (units 40 high scalars))
    ^ "\u{2026}"
    ^ String.concat "" (units 39 low (List.rev scalars))

let quote p =
  let b = Buffer.create (String.length p + 2) in
  Ecma.string b p;
  Buffer.contents b

(* [render quote] spells a reason with its paths quoted as JSON strings. Full
   paths come first, then shortened ones, then [overflow]. A path that cannot
   appear in valid text leaves the path-free [bare] cause, never a length
   complaint. *)
let reason render ~bare ~overflow =
  let attempt cut =
    match
      render (fun p ->
          check (String.is_valid_utf_8 p) "Invalid UTF-8.";
          quote (cut p))
    with
    | s -> ( match text s with () -> Some s | exception Contract_error _ -> None)
    | exception Contract_error _ -> None
  in
  let fits s = size (str s) <= Limits.summary in
  match attempt Fun.id with
  | None -> bare
  | Some s when fits s -> s
  | Some _ -> ( match attempt shorten with Some s when fits s -> s | _ -> overflow)
