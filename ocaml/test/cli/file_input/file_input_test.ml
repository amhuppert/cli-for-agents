(* Literal file input after selection through the public library. One command
   declares two string flags with distinct file limits and a secret file flag. The in-memory fixture host
   supplies contents and stdin, a wrapper injects read failures a disk cannot
   produce on demand, and the Unix host covers a real directory and FIFO. Causes
   and bounded paths follow "Offline Bind scope and file reads" in the native
   engine design. *)

open Cli_for_agents

let fail fmt = Printf.ksprintf failwith fmt
let member = Yojson.Basic.Util.member
let quoted p = Yojson.Basic.to_string (`String p)
let emoji = "\xf0\x9f\x98\x80"
let received : (string * string option) option ref = ref None
let origins : origin list ref = ref []
let secret : string option ref = ref None

let check_command =
  let input =
    let open Input in
    let+ source =
      required (flag ~file_max:16 "source" "Source text." (string ~max_length:6 ()))
    and+ parameters =
      optional
        (flag ~file_max:8 "parameters" "Parameters text." (string ~min_length:1 ()))
    and+ key = optional (flag ~secret:true "key" "Key file." (file ~max_bytes:8)) in
    (source, parameters, key)
  in
  command ~context:none ~input
    ~examples:[ ([ "--source=x" ], "Check a source.") ]
    (doc "check" "Check a source.")
    (read
       (lazy
         (fun request () (source, parameters, key) ->
           received := Some (source, parameters);
           secret := key;
           origins := request.input_files;
           ok (json `Null))))

let ping =
  command ~context:none ~input:(Input.pure ())
    ~examples:[ ([], "Report readiness.") ]
    (doc "ping" "Report readiness.")
    (read (lazy (fun _ () () -> ok (json `Null))))

let cli =
  create ~name:"probe" ~version:"1" ~globals:(Input.pure ()) ~doctor:[ "ping" ]
    ~artifacts:{ directory = "/artifacts"; forbidden_roots = [] }
    [ check_command; ping ]

let fixture ?stdin () =
  Testing.fixture ?stdin
    ~files:
      [
        ("/in/literal", "\xef\xbb\xbf\x00" ^ emoji);
        ("/in/empty", "");
        ("/in/nul", "{\x00}");
        ("/in/one-nul", "\x00");
        ("/in/key", "k3y");
        ("/in/three", emoji ^ emoji ^ emoji);
        ("/in/seven", emoji ^ emoji ^ emoji ^ "\x00");
        ("/in/seventeen", String.make 17 'a');
        ("/in/bad", "\xff");
      ]
    ~directories:[ "/in/dir" ] ()

let invoke ?(host = Testing.host (fixture ())) args =
  received := None;
  origins := [];
  secret := None;
  run ~host cli (("check" :: args) @ [ "--json" ])

let accepted name ?host args expected =
  let r = invoke ?host args in
  if r.exit_code <> 0 || !received <> Some expected then
    fail "%s: exit %d, received %s, output %S" name r.exit_code
      (match !received with
      | None -> "nothing"
      | Some (s, p) ->
          String.escaped s ^ " / " ^ Option.fold ~none:"-" ~some:String.escaped p)
      r.stdout

let refused name ?host ?hidden args ~message ~why =
  let r = invoke ?host args in
  let shows part =
    let n = String.length part and s = r.stdout in
    let rec at i = i + n <= String.length s && (String.sub s i n = part || at (i + 1)) in
    at 0
  in
  Option.iter (fun p -> if shows p then fail "%s: output shows %S" name p) hidden;
  let error = member "error" r.envelope in
  let field k = match member k error with `String s -> s | _ -> "" in
  if
    !received <> None
    || field "code" <> "KERNEL_INPUT"
    || field "message" <> message
    || field "why" <> why
  then
    fail "%s: handler %b, envelope %s\n expected why %S" name (!received <> None)
      (Yojson.Basic.to_string r.envelope)
      why

let unreadable = "Input file could not be read."
let cause path text = "Flag --source-file " ^ quoted path ^ " could not be read: " ^ text

(* Valid UTF-8 contents, including NUL, an initial BOM and empty text, reach the
   handler unchanged within the byte limit and the UTF-16 length bound. *)
let literal () =
  let f = fixture ~stdin:"\x00\x00" () in
  accepted "BOM, NUL and emoji"
    [ "--source-file"; "/in/literal" ]
    ("\xef\xbb\xbf\x00" ^ emoji, None);
  accepted "empty source and NUL parameters"
    [ "--parameters-file"; "/in/nul"; "--source-file"; "/in/empty" ]
    ("", Some "{\x00}");
  accepted "NUL on stdin" ~host:(Testing.host f)
    [ "--source=x"; "--parameters-file"; "-" ]
    ("x", Some "\x00\x00");
  accepted "single NUL meets the lower bound"
    [ "--source=x"; "--parameters-file"; "/in/one-nul" ]
    ("x", Some "\x00");
  refused "empty text below the lower bound"
    [ "--source=x"; "--parameters-file"; "/in/empty" ]
    ~message:"Input file value is invalid."
    ~why:
      "Flag --parameters-file \"/in/empty\" expected text with length >= 1, measured \
       length 0.";
  accepted "six UTF-16 units"
    [ "--source-file"; "/in/three" ]
    (emoji ^ emoji ^ emoji, None);
  refused "seven UTF-16 units"
    [ "--source-file"; "/in/seven" ]
    ~message:"Input file value is invalid."
    ~why:
      "Flag --source-file \"/in/seven\" expected text with length <= 6, measured length \
       7.";
  refused "distinct byte limit"
    [ "--source=x"; "--parameters-file"; "/in/three" ]
    ~message:"Input file exceeds its byte limit."
    ~why:"Flag --parameters-file \"/in/three\" exceeds the 8-byte limit.";
  refused "source byte limit"
    [ "--source-file"; "/in/seventeen" ]
    ~message:"Input file exceeds its byte limit."
    ~why:"Flag --source-file \"/in/seventeen\" exceeds the 16-byte limit.";
  refused "invalid UTF-8"
    [ "--source-file"; "/in/bad" ]
    ~message:"Input is not valid UTF-8."
    ~why:"Flag --source-file \"/in/bad\" is not valid UTF-8 text.";
  refused "stdin overflow"
    ~host:(Testing.host (fixture ~stdin:"123456789" ()))
    [ "--source=x"; "--parameters-file"; "-" ]
    ~message:"Input file exceeds its byte limit."
    ~why:"Flag --parameters-file stdin exceeds the 8-byte limit."

(* Files resolve in declaration order whatever the argument order. The first
   failure stops resolution before the next read and the handler. *)
let order () =
  let f = fixture () in
  accepted "declared order" ~host:(Testing.host f)
    [ "--parameters-file"; "/in/nul"; "--source-file"; "/in/empty" ]
    ("", Some "{\x00}");
  let paths = List.map (fun (o : origin) -> (o.name, o.path)) !origins in
  if paths <> [ ("source", "/in/empty"); ("parameters", "/in/nul") ] then
    fail "origins out of declaration order";
  if Testing.calls f <> [ "read /in/empty"; "read /in/nul" ] then
    fail "reads: %s" (String.concat ", " (Testing.calls f));
  let f = fixture () in
  refused "first failure" ~host:(Testing.host f)
    [ "--parameters-file"; "/in/seventeen"; "--source-file"; "/in/missing" ]
    ~message:unreadable
    ~why:(cause "/in/missing" "file does not exist.");
  if Testing.calls f <> [ "read /in/missing" ] then
    fail "reads after failure: %s" (String.concat ", " (Testing.calls f));
  refused "second flag fails"
    [ "--parameters-file"; "/in/seventeen"; "--source-file"; "/in/empty" ]
    ~message:"Input file exceeds its byte limit."
    ~why:"Flag --parameters-file \"/in/seventeen\" exceeds the 8-byte limit."

let failing ?(at = "/in/failing") exn =
  let base = Testing.host (fixture ()) in
  {
    base with
    Host.read_file =
      (fun ~cancelled ~max_bytes path ->
        if path = at then raise exn else base.read_file ~cancelled ~max_bytes path);
  }

let generic code =
  "file read failed" ^ code ^ "; check that it is a readable regular file."

let causes () =
  refused "missing"
    [ "--source-file"; "/in/missing" ]
    ~message:unreadable
    ~why:(cause "/in/missing" "file does not exist.");
  refused "directory"
    [ "--source-file"; "/in/dir" ]
    ~message:unreadable
    ~why:(cause "/in/dir" "path is a directory, not a file.");
  List.iter
    (fun (name, exn, text) ->
      refused name ~host:(failing exn)
        [ "--source-file"; "/in/failing" ]
        ~message:unreadable ~why:(cause "/in/failing" text))
    [
      ( "parent",
        Unix.Unix_error (Unix.ENOTDIR, "open", "/in/failing"),
        "a parent path component is not a directory." );
      ( "denied",
        Unix.Unix_error (Unix.EACCES, "open", "/in/failing"),
        "OS denied read access." );
      ( "not permitted",
        Unix.Unix_error (Unix.EPERM, "open", "/in/failing"),
        "OS denied read access." );
      ("non-regular", Unix.Unix_error (Unix.EINVAL, "read", "/in/failing"), generic "");
      ( "name too long",
        Unix.Unix_error (Unix.ENAMETOOLONG, "open", "/in/failing"),
        generic " (ENAMETOOLONG)" );
      ("loop", Unix.Unix_error (Unix.ELOOP, "open", "/in/failing"), generic " (ELOOP)");
      ("socket", Unix.Unix_error (Unix.ENXIO, "open", "/in/failing"), generic " (ENXIO)");
      ("unmapped errno", Unix.Unix_error (Unix.EIO, "read", "/in/failing"), generic "");
      ("unmapped exception", Failure "boom", generic "");
    ]

(* A secret file keeps its cause without its path, and a successful read omits its
   origin while keeping the public one. *)
let secrets () =
  refused "secret missing" ~hidden:"/in/missing"
    [ "--source=x"; "--key"; "/in/missing" ]
    ~message:unreadable ~why:"Secret Flag --key could not be read: file does not exist.";
  accepted "secret read" [ "--source-file"; "/in/empty"; "--key"; "/in/key" ] ("", None);
  if !secret <> Some "k3y" then fail "secret contents not received";
  let paths = List.map (fun (o : origin) -> (o.name, o.path)) !origins in
  if paths <> [ ("source", "/in/empty") ] then fail "secret origin disclosed"

(* The Unix host refuses a FIFO without waiting for a writer and keeps its
   synthetic EINVAL, which maps to the regular-file cause with no errno. *)
let unix () =
  let root = Unix.realpath (Filename.temp_dir "cli-file-input-" "") in
  let ( // ) = Filename.concat in
  let fifo = root // "fifo" and dir = root // "dir" and file = root // "file" in
  Fun.protect
    ~finally:(fun () ->
      List.iter (fun p -> try Sys.remove p with Sys_error _ -> ()) [ fifo; file ];
      List.iter (fun p -> try Unix.rmdir p with Unix.Unix_error _ -> ()) [ dir; root ])
    (fun () ->
      Unix.mkfifo fifo 0o600;
      Unix.mkdir dir 0o700;
      Out_channel.with_open_bin file (fun oc -> output_string oc "a\x00b");
      accepted "Unix NUL" ~host:Host.unix [ "--source-file"; file ] ("a\x00b", None);
      refused "Unix FIFO" ~host:Host.unix [ "--source-file"; fifo ] ~message:unreadable
        ~why:(cause fifo (generic ""));
      refused "Unix directory" ~host:Host.unix [ "--source-file"; dir ]
        ~message:unreadable
        ~why:(cause dir "path is a directory, not a file."))

(* A reason that fits keeps the full quoted path. Otherwise a path over 80 UTF-16
   units keeps its first 40 and last 39, and a reason that still does not fit keeps
   the flag and cause. A path that cannot appear in valid text leaves the flag and
   cause without the length suffix. *)
let paths () =
  let full = "/" ^ String.make 100 'b' in
  refused "full long path" [ "--source-file"; full ] ~message:unreadable
    ~why:(cause full "file does not exist.");
  let long = "/" ^ String.make 480 'a' in
  refused "shortened path" [ "--source-file"; long ] ~message:unreadable
    ~why:
      (cause
         ("/" ^ String.make 39 'a' ^ "\u{2026}" ^ String.make 39 'a')
         "file does not exist.");
  let del = "/in/\x7f" in
  refused "unreportable path"
    ~host:(failing ~at:del (Unix.Unix_error (Unix.ENOENT, "open", del)))
    [ "--source-file"; del ] ~message:unreadable
    ~why:"Flag --source-file could not be read: file does not exist.";
  let controls = "/" ^ String.make 200 '\x01' in
  let host = failing ~at:controls (Unix.Unix_error (Unix.ENOENT, "open", controls)) in
  refused "path fallback" ~host [ "--source-file"; controls ] ~message:unreadable
    ~why:
      "Flag --source-file could not be read: file does not exist. Its path exceeds the \
       diagnostic limit.";
  refused "fallback keeps the flag" ~host
    [ "--source=x"; "--parameters-file"; controls ]
    ~message:unreadable
    ~why:
      "Flag --parameters-file could not be read: file does not exist. Its path exceeds \
       the diagnostic limit."

let () =
  let failures =
    List.filter_map
      (fun (name, f) ->
        match f () with () -> None | exception Failure msg -> Some (name ^ ": " ^ msg))
      [
        ("literal", literal);
        ("order", order);
        ("causes", causes);
        ("secrets", secrets);
        ("unix", unix);
        ("paths", paths);
      ]
  in
  if failures <> [] then failwith (String.concat "\n" failures);
  print_endline "file input: ok"
