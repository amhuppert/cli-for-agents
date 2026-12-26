(* Artifact publication through the library's real read path. Unix cases run in a
   fresh private temporary directory each. In-memory fixture hosts, some with
   overridden calls, supply cancellation timing and failures a disk cannot produce
   on demand. Reasons follow "Publish explicit exports and automatic artifacts" in
   the native engine design. *)

open Cli_for_agents

let fail fmt = Printf.ksprintf failwith fmt
let ( // ) = Filename.concat

let write path content =
  Out_channel.with_open_bin path (fun oc -> output_string oc content)

let contents path = In_channel.with_open_bin path In_channel.input_all
let perm path = (Unix.stat path).Unix.st_perm land 0o777
let inode path = (Unix.stat path).Unix.st_ino
let at path json = List.fold_left (fun j k -> Yojson.Basic.Util.member k j) json path
let show (r : run_result) = String.escaped (r.stdout ^ r.stderr)
let sha s = Digestif.SHA256.(to_hex (digest_string s))
let emoji n = String.concat "" (List.init n (fun _ -> "\xf0\x9f\x98\x80"))
let summary_bytes s = String.length (Yojson.Basic.to_string (`String s))

let rec remove path =
  match (Unix.lstat path).Unix.st_kind with
  | Unix.S_DIR ->
      Unix.chmod path 0o700;
      Array.iter (fun name -> remove (path // name)) (Sys.readdir path);
      Unix.rmdir path
  | _ -> Unix.unlink path
  | exception Unix.Unix_error (Unix.ENOENT, _, _) -> ()

let with_root f =
  let root = Unix.realpath (Filename.temp_dir "cli-publication-" "") in
  Fun.protect ~finally:(fun () -> remove root) (fun () -> f root)

let expect_error ?arg name expected f =
  match f () with
  | _ -> fail "%s: expected %s" name (Unix.error_message expected)
  | exception Unix.Unix_error (e, _, a) -> (
      if e <> expected then fail "%s: got %s" name (Unix.error_message e);
      match arg with
      | Some x when a <> x -> fail "%s: argument %S, expected %S" name a x
      | _ -> ())

let collision name f =
  match f () with
  | () -> fail "%s: expected Collision" name
  | exception Host.Collision -> ()

(* "item show" returns [value], or refuses with it as data. "item save" returns
   binary bytes. A resolver on "spare" lets the items run with no policy. *)
let refused_item = error_kind "ITEM_REFUSED" Usage "The item was refused."
let value = ref (`Null : json)
let refusing = ref false
let blob = "\x00\xff\x7f\nbinary"

type source = Static of policy | Unavailable | Broken

let probe ?(max_bytes = 65536) source =
  let unit = Input.pure () in
  let items =
    match source with
    | Broken -> context ~artifacts:(fun _ () _ -> failwith "unavailable") (fun _ -> Ok ())
    | Static _ | Unavailable -> none
  in
  let item name output action =
    command ~context:items ~input:unit ~output
      ~examples:[ ([], "Run the item.") ]
      (doc ("item " ^ name) "Run an item.")
      action
  in
  let show =
    item "show" Artifact
      (read
         (lazy
           (fun _ () () ->
             if !refusing then
               Error (refuse ~data:(json !value) (error refused_item "Item refused."))
             else ok (json !value))))
  and save =
    item "save" Binary
      (read
         (lazy
           (fun _ () () ->
             binary ~basename:"blob.bin" ~media_type:"application/octet-stream"
               ~summary:(json `Null) blob)))
  and spare =
    command
      ~context:
        (context
           ~artifacts:(fun _ () _ -> { directory = "/unused"; forbidden_roots = [] })
           (fun _ -> Ok ()))
      ~input:unit
      ~examples:[ ([], "Supply a resolver.") ]
      (doc "spare" "Supply a resolver.")
      (read (lazy (fun _ () () -> ok (json `Null))))
  in
  create ~name:"probe" ~version:"1" ~globals:unit
    ~groups:[ doc "item" "Items." ]
    ~errors:[ refused_item ] ~doctor:[ "item"; "show" ]
    ?artifacts:(match source with Static p -> Some p | Unavailable | Broken -> None)
    ~max_bytes [ show; save; spare ]

let invoke ?(host = Host.unix) ?cancelled ?max_bytes source args =
  run ~host ?cancelled (probe ?max_bytes source) args

let outside =
  "destination is outside the artifact directory. --out writes only inside it, so an \
   export can never replace a project file; pass a bare filename or a path under that \
   directory."

let forbidden =
  "destination is inside a forbidden root, which keeps exports out of application data; \
   choose another path inside the artifact directory."

let unresolved = "destination path could not be resolved."

let no_parent =
  "parent directory does not exist; create it or pass a bare filename to --out."

let reserved =
  "destination is a content-addressed artifact that an earlier receipt describes; choose \
   another name."

let unprintable =
  "destination path contains characters a receipt cannot report; choose another name."

let oversized = "artifact manifest exceeds its protocol byte limit."
let is_directory = "destination names a directory; name a file inside it."
let nonregular = "destination exists and is not a regular file; choose another name."

let conflict =
  "content-addressed name collision: a different file already holds this name; inspect \
   the artifact directory."

let no_space = "filesystem has no space for the artifact."
let generic = "Artifact delivery failed; optional detail omitted."
let preparation = "Artifact directory preparation was cancelled."

let written dest dir cause =
  "Artifact delivery failed for \"" ^ dest ^ "\" (artifact directory \"" ^ dir ^ "\"): "
  ^ cause

let manifest_keys =
  [ "path"; "format"; "mediaType"; "bytes"; "sha256"; "reason"; "contains" ]

(* A receipt in field order that describes exactly the bytes read back. *)
let receipt ?(read = contents) name (r : run_result) ~reason path bytes =
  if r.exit_code <> 0 then fail "%s: exit %d: %s" name r.exit_code (show r);
  let m = at [ "payload"; "artifact" ] r.envelope in
  (match m with
  | `Assoc fields when List.map fst fields = manifest_keys -> ()
  | _ -> fail "%s: manifest fields: %s" name (show r));
  if
    at [ "path" ] m <> `String path
    || at [ "bytes" ] m <> `Int (String.length bytes)
    || at [ "sha256" ] m <> `String (sha bytes)
    || at [ "reason" ] m <> `String reason
  then fail "%s: manifest: %s" name (show r);
  if read path <> bytes then fail "%s: published bytes" name

(* A primary delivery failure with exactly this reason. *)
let failed ?(code = "KERNEL_OUTPUT") name (r : run_result) why =
  let error = at [ "error" ] r.envelope in
  if
    r.exit_code <> 1
    || at [ "code" ] error <> `String code
    || at [ "message" ] error <> `String "Artifact delivery failed."
    || at [ "why" ] error <> `String why
  then fail "%s: expected %s %S: %s" name code why (show r)

(* Temporary paths can be long. A reason that would not fit with full paths is
   checked by its cause. *)
let failed_at name r ~dest ~dir cause =
  let full = written dest dir cause in
  if summary_bytes full <= Limits.summary then failed name r full
  else
    match at [ "error"; "why" ] r.envelope with
    | `String why when r.exit_code = 1 && String.ends_with ~suffix:(" " ^ cause) why -> ()
    | _ -> fail "%s: expected %S: %s" name cause (show r)

let explicit_unix () =
  with_root (fun root ->
      let dir = root // "art" in
      Unix.mkdir dir 0o700;
      let source = Static { directory = dir; forbidden_roots = [ dir // "private" ] } in
      let export target = invoke source [ "--json"; "item"; "show"; "--out=" ^ target ] in
      value := `Null;
      refusing := false;
      let null = "null\n" and hex = String.make 64 'a' in
      let replaced name target path =
        receipt name (export target) ~reason:"explicit_out" path null;
        if perm path <> 0o600 then fail "%s: mode %o" name (perm path)
      in
      (* Ordinary files are replaced privately, even with identical bytes, directly,
         through a link and through a link with a reserved-looking name. *)
      Unix.symlink "linked.json" (dir // "alias");
      Unix.symlink "plain.json" (dir // (hex ^ "-alias"));
      List.iter
        (fun (name, old, target, file) ->
          let path = dir // file in
          write path old;
          Unix.chmod path 0o640;
          let before = inode path in
          replaced name target path;
          if inode path = before then fail "%s: rewritten in place" name)
        [
          ("changed", "old", "changed.json", "changed.json");
          ("identical", null, "same.json", "same.json");
          ("absolute", "old", dir // "abs.json", "abs.json");
          ("link", "old", "alias", "linked.json");
          ("reserved-looking link", "old", hex ^ "-alias", "plain.json");
        ];
      List.iter
        (fun link ->
          if (Unix.lstat (dir // link)).Unix.st_kind <> Unix.S_LNK then
            fail "%s: link replaced" link)
        [ "alias"; hex ^ "-alias" ];
      (* New files, including an uppercase or 63-digit prefix. *)
      List.iter
        (fun name -> replaced name name (dir // name))
        [ "fresh.json"; String.make 64 'A' ^ "-x"; String.make 63 'a' ^ "-x" ];
      (* A resolved reserved basename is refused, missing or identical, through a
         link or with a final slash. A missing parent comes first. *)
      let same = dir // (hex ^ "-same") in
      write same null;
      Unix.chmod same 0o640;
      Unix.symlink (hex ^ "-target") (dir // "nice");
      List.iter
        (fun (target, dest) ->
          failed_at ("reserved " ^ target) (export target) ~dest ~dir reserved)
        [
          (hex ^ "-new", dir // (hex ^ "-new"));
          (hex ^ "-same", same);
          ("nice", dir // (hex ^ "-target"));
          (hex ^ "-slash/", dir // (hex ^ "-slash/"));
        ];
      if contents same <> null || perm same <> 0o640 then fail "reserved: file changed";
      failed_at "missing parent first"
        (export ("none/" ^ hex ^ "-x"))
        ~dest:(dir // "none" // (hex ^ "-x"))
        ~dir no_parent;
      (* An explicit name must be text. *)
      failed "space" (export " ") generic;
      (* A resolved DEL leaves only the path-free cause. A quoted LF is printable. *)
      write (dir // "a\x7fb") "old";
      Unix.symlink "a\x7fb" (dir // "del");
      failed "DEL" (export "del") ("Artifact delivery failed: " ^ unprintable);
      if contents (dir // "a\x7fb") <> "old" then fail "DEL: file changed";
      Unix.symlink "a\nb" (dir // "lf");
      failed_at "LF" (export "lf") ~dest:(dir ^ "/a\\nb") ~dir unprintable;
      (* Containment uses the canonical destination. *)
      failed_at "outside"
        (export (root // "outside.json"))
        ~dest:(root // "outside.json") ~dir outside;
      failed_at "sibling"
        (export "../art-sibling.json")
        ~dest:(root // "art-sibling.json") ~dir outside;
      failed_at "itself" (export ".") ~dest:dir ~dir outside;
      failed_at "forbidden" (export "private/x.json")
        ~dest:(dir // "private" // "x.json")
        ~dir forbidden;
      (* Directories, directory-only names and other entries are not replaced. *)
      Unix.mkdir (dir // "sub") 0o700;
      failed_at "directory" (export "sub") ~dest:(dir // "sub") ~dir is_directory;
      failed_at "directory-only" (export "new/") ~dest:(dir // "new/") ~dir is_directory;
      Unix.mkfifo (dir // "pipe") 0o600;
      failed_at "pipe" (export "pipe") ~dest:(dir // "pipe") ~dir nonregular;
      if (Unix.lstat (dir // "pipe")).Unix.st_kind <> Unix.S_FIFO then
        fail "pipe replaced";
      (* Resolution failures display the lexically normalized target. *)
      write (dir // "file") "f";
      failed_at "file ancestor" (export "file/x")
        ~dest:(dir // "file" // "x")
        ~dir unresolved;
      Unix.symlink "loop" (dir // "loop");
      failed_at "loop" (export "loop/../x") ~dest:(dir // "x") ~dir unresolved;
      failed_at "missing parent" (export "none/x.json")
        ~dest:(dir // "none" // "x.json")
        ~dir no_parent;
      (* A link inside the directory resolves before '..', so this escape names
         the sibling's file. Lexical normalization would have replaced the inside
         file instead. Both stay as they were. *)
      Unix.mkdir (root // "sibling") 0o700;
      Unix.mkdir (root // "sibling" // "child") 0o700;
      write (root // "sibling" // "keep") "outside";
      write (dir // "keep") "inside";
      Unix.symlink (root // "sibling" // "child") (dir // "escape");
      failed_at "link escape" (export "escape/../keep")
        ~dest:(root // "sibling" // "keep")
        ~dir outside;
      if contents (root // "sibling" // "keep") <> "outside" then
        fail "link escape: outside changed";
      if contents (dir // "keep") <> "inside" then fail "link escape: inside changed";
      if Sys.file_exists (root // "sibling" // "child" // "keep") then
        fail "link escape: wrote")

let automatic_unix () =
  with_root (fun root ->
      let dir = root // "art" in
      let source = Static { directory = dir; forbidden_roots = [] } in
      value := `String (String.make 9000 'x');
      refusing := false;
      let spill () =
        invoke ~max_bytes:Limits.minimum_output source [ "--json"; "item"; "show" ]
      in
      let first = spill () in
      let path =
        match at [ "payload"; "artifact"; "path" ] first.envelope with
        | `String p -> p
        | _ -> fail "spill: %s" (show first)
      in
      let saved = contents path in
      if path <> dir // (sha saved ^ "-response.json") then fail "spill: name %S" path;
      receipt "spill" first ~reason:"stdout_budget_exceeded" path saved;
      if perm path <> 0o600 then fail "spill: mode %o" (perm path);
      (* Identical bytes are reused. Anything else at the name is refused and kept. *)
      let before = inode path in
      receipt "reuse" (spill ()) ~reason:"stdout_budget_exceeded" path saved;
      if inode path <> before then fail "reuse: replaced";
      Unix.unlink path;
      write path "other";
      failed_at "conflict" (spill ()) ~dest:path ~dir conflict;
      if contents path <> "other" then fail "conflict: file changed";
      Unix.unlink path;
      Unix.mkdir path 0o700;
      failed_at "directory" (spill ()) ~dest:path ~dir conflict;
      Unix.rmdir path;
      (* A refused command keeps its exit and saves its whole response. *)
      refusing := true;
      let r = spill () in
      refusing := false;
      (match at [ "payload"; "artifact" ] r.envelope with
      | m
        when r.exit_code = 2 && at [ "error"; "code" ] r.envelope = `String "ITEM_REFUSED"
        -> (
          match at [ "path" ] m with
          | `String p when at [ "sha256" ] m = `String (sha (contents p)) -> ()
          | _ -> fail "refused spill: %s" (show r))
      | _ -> fail "refused spill: %s" (show r));
      (* Binary data are published unchanged under their digest or as a replacing
         export. *)
      let addressed = dir // (sha blob ^ "-blob.bin") in
      receipt "binary"
        (invoke source [ "--json"; "item"; "save" ])
        ~reason:"binary_request" addressed blob;
      receipt "binary again"
        (invoke source [ "--json"; "item"; "save" ])
        ~reason:"binary_request" addressed blob;
      write (dir // "blob.out") "old";
      Unix.chmod (dir // "blob.out") 0o640;
      receipt "binary export"
        (invoke source [ "--json"; "item"; "save"; "--out=blob.out" ])
        ~reason:"explicit_out" (dir // "blob.out") blob;
      if perm (dir // "blob.out") <> 0o600 then fail "binary export: mode")

let art = Static { directory = "/art"; forbidden_roots = [ "/forbidden" ] }

(* [change stop host] may request cancellation from inside a host call. *)
let fixture_run ?(fixture = fun () -> Testing.fixture ~directories:[ "/art" ] ())
    ?(change = fun _ h -> h) ?(source = art) ?(item = "show") ?max_bytes args =
  let stop = ref false in
  let f = fixture () in
  let r =
    invoke
      ~host:(change stop (Testing.host f))
      ~cancelled:(fun () -> !stop)
      ?max_bytes source
      ([ "--json"; "item"; item ] @ args)
  in
  (r, f)

let unwritten name f =
  if List.exists (String.starts_with ~prefix:"write ") (Testing.calls f) then
    fail "%s: wrote" name

let in_memory f p = List.assoc p (Testing.files f)

let controlled () =
  value := `Null;
  refusing := false;
  let out = [ "--out=x.json" ] in
  let denied = Unix.Unix_error (Unix.EACCES, "stat", "/art") in
  (* Cancellation during preparation, including a host failure while cancelled. *)
  let r, f =
    fixture_run out ~change:(fun stop h ->
        {
          h with
          Host.canonical =
            (fun p ->
              if p = "/art" then stop := true;
              h.Host.canonical p);
        })
  in
  failed ~code:"KERNEL_CANCELLED" "cancelled resolution" r preparation;
  unwritten "cancelled resolution" f;
  let failing_kind ?(cancel = false) result stop (h : Host.t) =
    {
      h with
      Host.kind =
        (fun p ->
          if p = "/art" then (
            if cancel then stop := true;
            result ())
          else h.Host.kind p);
    }
  in
  let r, _ =
    fixture_run out ~change:(failing_kind ~cancel:true (fun () -> raise denied))
  in
  failed ~code:"KERNEL_CANCELLED" "failure while cancelled" r preparation;
  let r, _ = fixture_run out ~change:(failing_kind (fun () -> raise denied)) in
  failed "denied" r
    "Artifact directory \"/art\" could not be accessed; the OS denied permission.";
  (* An explicit policy refusal keeps its cause. *)
  let r, _ = fixture_run out ~change:(failing_kind ~cancel:true (fun () -> Host.File)) in
  failed "file while cancelled" r
    "Artifact directory \"/art\" is a file, not a directory.";
  (* After preparation, cancellation before hashing or publishing is a generic
     output failure. *)
  let stop_on_kind n stop (h : Host.t) =
    let calls = ref 0 in
    {
      h with
      Host.kind =
        (fun p ->
          incr calls;
          if !calls = n then stop := true;
          h.Host.kind p);
    }
  in
  let r, f = fixture_run out ~change:(stop_on_kind 1) in
  failed "before hashing" r generic;
  if List.mem "canonical /art/x.json" (Testing.calls f) then
    fail "before hashing: resolved";
  let r, f = fixture_run out ~change:(stop_on_kind 2) in
  failed "before publication" r generic;
  if not (List.mem "canonical /art/x.json" (Testing.calls f)) then
    fail "before publication: unresolved";
  unwritten "before publication" f;
  (* A write failure keeps its cause and a completed write stands. *)
  let publishing action stop (h : Host.t) =
    { h with Host.publish = (fun ~replace p s -> action stop h ~replace p s) }
  in
  let r, _ =
    fixture_run out
      ~change:
        (publishing (fun stop _ ~replace:_ _ _ ->
             stop := true;
             raise (Unix.Unix_error (Unix.ENOSPC, "write", ""))))
  in
  failed "full disk while cancelled" r (written "/art/x.json" "/art" no_space);
  let r, f =
    fixture_run out
      ~change:
        (publishing (fun stop h ~replace p s ->
             h.Host.publish ~replace p s;
             stop := true))
  in
  receipt ~read:(in_memory f) "write while cancelled" r ~reason:"explicit_out"
    "/art/x.json" "null\n";
  (* Only an explicit export replaces. *)
  let modes = ref [] in
  let record =
    publishing (fun _ h ~replace p s ->
        modes := replace :: !modes;
        h.Host.publish ~replace p s)
  in
  ignore (fixture_run out ~change:record);
  ignore (fixture_run [] ~change:record ~item:"save");
  if List.rev !modes <> [ true; false ] then fail "replacement modes";
  (* Policy paths are text before any host call. *)
  let r, f =
    fixture_run out ~source:(Static { directory = "/art\x7f"; forbidden_roots = [] })
  in
  failed "invalid policy" r
    "Artifact policy is invalid; expected a directory path and forbidden root paths.";
  if Testing.calls f <> [] then fail "invalid policy: host calls";
  (* The directory is created only when missing. Policy reasons name the
     configured spelling. *)
  let r, f = fixture_run out ~fixture:(fun () -> Testing.fixture ()) in
  receipt ~read:(in_memory f) "created" r ~reason:"explicit_out" "/art/x.json" "null\n";
  if not (List.mem "ensure /art" (Testing.calls f)) then fail "created: no ensure";
  let r, _ =
    fixture_run out ~fixture:(fun () -> Testing.fixture ~files:[ ("/art", "x") ] ())
  in
  failed "file directory" r "Artifact directory \"/art\" is a file, not a directory.";
  let r, _ =
    fixture_run out
      ~fixture:(fun () -> Testing.fixture ~files:[ ("/f", "x") ] ())
      ~source:(Static { directory = "/f/art"; forbidden_roots = [] })
  in
  failed "file ancestor" r
    "Artifact directory \"/f/art\" has an ancestor that is not a directory.";
  let r, f =
    fixture_run out
      ~fixture:(fun () -> Testing.fixture ())
      ~source:(Static { directory = "/art/"; forbidden_roots = [ "/art" ] })
  in
  failed "forbidden directory" r
    "Artifact directory \"/art/\" is inside a forbidden root.";
  if List.mem "ensure /art" (Testing.calls f) then fail "forbidden directory: created";
  let r, _ =
    fixture_run out ~change:(fun _ h ->
        {
          h with
          Host.canonical =
            (fun p -> if p = "/forbidden" then raise denied else h.Host.canonical p);
        })
  in
  failed "forbidden root" r
    "Artifact directory \"/art\" could not be checked; a forbidden root could not be \
     resolved."

(* The fixture host follows the documented contract, and delivery reports the
   matching causes. *)
let fixture_host () =
  let f = Testing.fixture ~files:[ ("/d/file", "x") ] ~directories:[ "/d/sub" ] () in
  let h = Testing.host f in
  List.iter
    (fun (input, expected) ->
      let got = h.Host.canonical input in
      if got <> expected then fail "canonical %S: got %S" input got)
    [
      ("/d/missing/.", "/d/missing/");
      ("/d/sub/", "/d/sub");
      ("/d/new/../x", "/d/x");
      ("rel", "/rel");
      ("/d/new\nline", "/d/new\nline");
    ];
  expect_error ~arg:"/d/file/." "file ancestor" Unix.ENOTDIR (fun () ->
      h.Host.canonical "/d/file/x");
  expect_error "replace directory" Unix.EISDIR (fun () ->
      h.Host.publish ~replace:true "/d/sub" "y");
  expect_error "directory-only" Unix.EISDIR (fun () ->
      h.Host.publish ~replace:true "/d/new/" "y");
  expect_error ~arg:"/d/none" "missing parent" Unix.ENOENT (fun () ->
      h.Host.publish ~replace:true "/d/none/x" "y");
  expect_error ~arg:"/d/file" "file parent" Unix.ENOTDIR (fun () ->
      h.Host.publish ~replace:false "/d/file/x" "y");
  collision "addressed directory" (fun () -> h.Host.publish ~replace:false "/d/sub" "y");
  h.Host.publish ~replace:true "/d/file" "y";
  h.Host.publish ~replace:false "/d/file" "y";
  collision "addressed bytes" (fun () -> h.Host.publish ~replace:false "/d/file" "z");
  if Testing.files f <> [ ("/d/file", "y") ] then fail "fixture files";
  value := `Null;
  refusing := false;
  let fixture () =
    Testing.fixture ~files:[ ("/art/file", "f") ] ~directories:[ "/art/sub" ] ()
  in
  List.iter
    (fun (target, dest, cause) ->
      let r, f = fixture_run ~fixture [ "--out=" ^ target ] in
      failed ("fixture " ^ target) r (written dest "/art" cause);
      if Testing.files f <> [ ("/art/file", "f") ] then fail "fixture %s: files" target)
    [
      ("new/", "/art/new/", is_directory);
      ("sub", "/art/sub", is_directory);
      ("file/x", "/art/file/x", unresolved);
      ("none/x", "/art/none/x", no_parent);
    ];
  let r, f = fixture_run ~fixture [ "--out=file" ] in
  receipt ~read:(in_memory f) "fixture replacement" r ~reason:"explicit_out" "/art/file"
    "null\n";
  (* A directory at a content-addressed name is a collision. *)
  value := `String (String.make 9000 'x');
  let spill fixture = fixture_run ~fixture ~max_bytes:Limits.minimum_output [] in
  let r, _ = spill (fun () -> Testing.fixture ~directories:[ "/art" ] ()) in
  let path =
    match at [ "payload"; "artifact"; "path" ] r.envelope with
    | `String p -> p
    | _ -> fail "fixture spill: %s" (show r)
  in
  let r, _ = spill (fun () -> Testing.fixture ~directories:[ "/art"; path ] ()) in
  failed "fixture addressed directory" r (written path "/art" conflict)

let unavailable () =
  let big = `String (String.make 9000 'x') in
  let spill ?(args = []) ?(item = "show") source =
    let f = Testing.fixture () in
    ( invoke ~host:(Testing.host f) ~max_bytes:Limits.minimum_output source
        ([ "--json"; "item"; item ] @ args),
      f )
  in
  (* Without a policy an automatic overflow omits detail and adds no failure. *)
  value := big;
  refusing := false;
  let r, f = spill Unavailable in
  if
    r.exit_code <> 0
    || at [ "payload"; "data" ] r.envelope <> `Assoc [ ("omitted", `Bool true) ]
    || at [ "error" ] r.envelope <> `Null
    || at [ "issues" ] r.envelope
       <> `List
            [
              `Assoc
                [
                  ("code", `String "KERNEL_OUTPUT");
                  ( "message",
                    `String "Optional response detail omitted; no artifact available." );
                ];
            ]
  then fail "omitted success: %s" (show r);
  if Testing.calls f <> [] then fail "omitted success: host calls";
  refusing := true;
  let r, f = spill Unavailable in
  if
    r.exit_code <> 2
    || at [ "error"; "code" ] r.envelope <> `String "ITEM_REFUSED"
    || at [ "error"; "secondary" ] r.envelope <> `List []
    || at [ "payload"; "data" ] r.envelope <> `Assoc [ ("omitted", `Bool true) ]
  then fail "omitted refusal: %s" (show r);
  if Testing.calls f <> [] then fail "omitted refusal: host calls";
  (* Explicit and binary requests need storage. *)
  refusing := false;
  value := `Null;
  let missing =
    "Artifact policy is unavailable because the command did not reach policy collection."
  in
  failed "explicit" (fst (spill ~args:[ "--out=x.json" ] Unavailable)) missing;
  failed "binary" (fst (spill ~item:"save" Unavailable)) missing;
  (* A failed resolver is a distinct failure, secondary after a command error. *)
  value := big;
  let collection = "Artifact policy could not be collected." in
  failed "broken resolver" (fst (spill Broken)) collection;
  refusing := true;
  let r, _ = spill Broken in
  refusing := false;
  if
    r.exit_code <> 2
    || at [ "error"; "code" ] r.envelope <> `String "ITEM_REFUSED"
    || at [ "error"; "secondary" ] r.envelope
       <> `List
            [
              `Assoc
                [ ("code", `String "KERNEL_OUTPUT"); ("message", `String collection) ];
            ]
  then fail "broken resolver after refusal: %s" (show r)

(* A command error stays primary and an export failure becomes secondary. *)
let secondary () =
  value := `Null;
  refusing := true;
  let r, f = fixture_run [ "--out=none/x.json" ] in
  refusing := false;
  if
    r.exit_code <> 2
    || at [ "error"; "code" ] r.envelope <> `String "ITEM_REFUSED"
    || at [ "error"; "secondary" ] r.envelope
       <> `List
            [
              `Assoc
                [
                  ("code", `String "KERNEL_OUTPUT");
                  ("message", `String (written "/art/none/x.json" "/art" no_parent));
                ];
            ]
  then fail "secondary: %s" (show r);
  unwritten "secondary" f

(* A manifest over 2,048 bytes refuses before replacing an existing file. The
   shortened destination cuts a pair after its high unit on the left. *)
let oversized_manifest () =
  value := `Null;
  refusing := false;
  let deep = String.concat "/" (List.init 20 (fun _ -> String.make 100 'd')) in
  let rel = String.make 34 'a' ^ emoji 1 ^ "/" ^ deep ^ "/kept" in
  let kept = "/art/" ^ rel in
  let r, f =
    fixture_run
      ~fixture:(fun () -> Testing.fixture ~files:[ (kept, "old") ] ())
      [ "--out=" ^ rel ]
  in
  let shortened =
    "/art/" ^ String.make 34 'a' ^ "\\ud83d\xe2\x80\xa6" ^ String.make 34 'd' ^ "/kept"
  in
  failed "manifest" r (written shortened "/art" oversized);
  if in_memory f kept <> "old" then fail "manifest: kept file changed";
  unwritten "manifest" f

(* Paths are quoted as JSON and shortened by UTF-16 units only on overflow. *)
let bounded () =
  value := `Null;
  refusing := false;
  let refused_in dir out =
    fst
      (fixture_run
         ~fixture:(fun () -> Testing.fixture ~directories:[ dir ] ())
         ~source:(Static { directory = dir; forbidden_roots = [] })
         [ "--out=" ^ out ])
  in
  let dir = "/work/" ^ emoji 12 ^ "/.cc/temp/cctl-artifacts" in
  let why =
    "Artifact delivery failed for \"/work/" ^ emoji 12 ^ "/.cc/temp/\xe2\x80\xa6\\ude00"
    ^ emoji 19 ^ "\" (artifact directory \"" ^ dir ^ "\"): " ^ outside
  in
  if summary_bytes why <> 466 then fail "supplementary cut: %d bytes" (summary_bytes why);
  failed "supplementary cut"
    (refused_in dir ("../" ^ String.concat "/" [ emoji 50; emoji 50; emoji 50 ]))
    why;
  (* Shortened paths that still overflow leave the path-free reason. *)
  failed "overflow"
    (refused_in ("/" ^ emoji 50 ^ "/" ^ emoji 50) ("../" ^ emoji 49))
    ("Artifact delivery failed: " ^ outside
   ^ " Destination and artifact directory paths exceed the diagnostic limit.")

let () =
  explicit_unix ();
  automatic_unix ();
  controlled ();
  fixture_host ();
  unavailable ();
  secondary ();
  oversized_manifest ();
  bounded ()
