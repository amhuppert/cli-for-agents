open Protocol

(* Local delta. JSON.stringify bytes for a value supplied in JavaScript
   enumeration order. A string is strict UTF-8 except that one complete
   three-byte WTF-8 sequence stands for one isolated UTF-16 unit. A high unit
   directly followed by a low unit would spell a pair noncanonically. *)

type t = { value : json; bytes : string }

let hex = "0123456789abcdef"

let escape b n =
  Buffer.add_string b "\\u";
  List.iter (fun shift -> Buffer.add_char b hex.[(n lsr shift) land 15]) [ 12; 8; 4; 0 ]

let string b s =
  let n = String.length s in
  let invalid () = raise (Contract_error "Invalid JavaScript string.") in
  let byte i = if i < n then Char.code s.[i] else invalid () in
  let tail i =
    let c = byte i in
    if c land 0xc0 <> 0x80 then invalid ();
    c land 0x3f
  in
  let rec go i high =
    if i < n then
      let c = Char.code s.[i] in
      if c < 0x80 then (
        (match c with
        | 0x22 -> Buffer.add_string b "\\\""
        | 0x5c -> Buffer.add_string b "\\\\"
        | 0x08 -> Buffer.add_string b "\\b"
        | 0x0c -> Buffer.add_string b "\\f"
        | 0x0a -> Buffer.add_string b "\\n"
        | 0x0d -> Buffer.add_string b "\\r"
        | 0x09 -> Buffer.add_string b "\\t"
        | c when c < 0x20 -> escape b c
        | c -> Buffer.add_char b (Char.chr c));
        go (i + 1) false)
      else if c < 0xc2 then invalid ()
      else if c < 0xe0 then (
        ignore (tail (i + 1));
        Buffer.add_substring b s i 2;
        go (i + 2) false)
      else if c < 0xf0 then (
        let c1 = tail (i + 1) in
        let c2 = tail (i + 2) in
        let u = ((c land 0x0f) lsl 12) lor (c1 lsl 6) lor c2 in
        if u < 0x800 then invalid ();
        if u >= 0xd800 && u <= 0xdfff then (
          if high && u >= 0xdc00 then invalid ();
          escape b u;
          go (i + 3) (u < 0xdc00))
        else (
          Buffer.add_substring b s i 3;
          go (i + 3) false))
      else if c < 0xf5 then (
        let c1 = tail (i + 1) in
        let c2 = tail (i + 2) in
        let c3 = tail (i + 3) in
        let u = ((c land 0x07) lsl 18) lor (c1 lsl 12) lor (c2 lsl 6) lor c3 in
        if u < 0x10000 || u > 0x10ffff then invalid ();
        Buffer.add_substring b s i 4;
        go (i + 4) false)
      else invalid ()
  in
  Buffer.add_char b '"';
  go 0 false;
  Buffer.add_char b '"'

(* [safe] refuses integers outside the JavaScript safe range. An envelope
   around checked data also holds ordinary fields, written as before. [indent]
   gives the rows of a nonempty container their own lines, two spaces deeper
   per level, as [JSON.stringify(value, null, 2)] does. *)
let write ?(indent = false) ~safe v =
  let b = Buffer.create 256 in
  let row depth =
    if indent then (
      Buffer.add_char b '\n';
      for _ = 1 to depth do
        Buffer.add_string b "  "
      done)
  in
  let group depth opening closing rows each =
    Buffer.add_char b opening;
    List.iteri
      (fun i x ->
        if i > 0 then Buffer.add_char b ',';
        row (depth + 1);
        each x)
      rows;
    if rows <> [] then row depth;
    Buffer.add_char b closing
  in
  let rec value depth : json -> unit = function
    | `Null -> Buffer.add_string b "null"
    | `Bool x -> Buffer.add_string b (if x then "true" else "false")
    | `Int n ->
        check ((not safe) || safe_int n) "Unsafe integer.";
        Buffer.add_string b (string_of_int n)
    | `Float f ->
        check (Float.is_finite f) "Nonfinite number.";
        Buffer.add_string b (if f = 0. then "0" else Dtoa.ecma_string_of_float f)
    | `String s -> string b s
    | `List xs -> group depth '[' ']' xs (value (depth + 1))
    | `Assoc pairs ->
        let seen = Hashtbl.create 8 in
        group depth '{' '}' pairs (fun (k, x) ->
            check (not (Hashtbl.mem seen k)) "Duplicate JSON field.";
            Hashtbl.add seen k ();
            string b k;
            Buffer.add_string b (if indent then ": " else ":");
            value (depth + 1) x)
  in
  value 0 v;
  Buffer.contents b

let encode v = { value = v; bytes = write ~safe:true v }
let value t = t.value
let bytes t = t.bytes
let indented t = write ~indent:true ~safe:true t.value
let envelope v = write ~safe:false v
