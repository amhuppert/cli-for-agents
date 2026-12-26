(* Real-disk checks of the public Unix host. Every case runs in a fresh private
   temporary directory and never touches configuration. *)

open Cli_for_agents

let fail fmt = Printf.ksprintf failwith fmt
let ( // ) = Filename.concat

let write path content =
  Out_channel.with_open_bin path (fun oc -> output_string oc content)

let contents path = In_channel.with_open_bin path In_channel.input_all
let perm path = (Unix.stat path).Unix.st_perm land 0o777
let inode path = (Unix.stat path).Unix.st_ino
let entries dir = List.sort compare (Array.to_list (Sys.readdir dir))

let rec remove path =
  match (Unix.lstat path).Unix.st_kind with
  | Unix.S_DIR ->
      Unix.chmod path 0o700;
      Array.iter (fun name -> remove (path // name)) (Sys.readdir path);
      Unix.rmdir path
  | _ -> Unix.unlink path
  | exception Unix.Unix_error (Unix.ENOENT, _, _) -> ()

let with_root f =
  let root = Unix.realpath (Filename.temp_dir "cli-host-" "") in
  let cwd = Sys.getcwd () in
  Fun.protect
    ~finally:(fun () ->
      Sys.chdir cwd;
      remove root)
    (fun () -> f root)

let expect_error ?arg name expected f =
  match f () with
  | _ -> fail "%s: expected %s" name (Unix.error_message expected)
  | exception Unix.Unix_error (e, _, a) -> (
      if e <> expected then fail "%s: got %s" name (Unix.error_message e);
      match arg with
      | Some x when a <> x -> fail "%s: argument %S, expected %S" name a x
      | _ -> ())

let canonical () =
  with_root (fun root ->
      let c = Host.unix.Host.canonical in
      Unix.mkdir (root // "here") 0o700;
      Unix.mkdir (root // "here" // "inside") 0o700;
      write (root // "file") "x";
      Unix.symlink "here/inside" (root // "link");
      Unix.symlink (root // "here") (root // "abs");
      Unix.symlink "missing-target" (root // "dangle");
      Unix.symlink "unused/" (root // "dirlink");
      Unix.symlink "file" (root // "filelink");
      Unix.symlink "loop2" (root // "loop1");
      Unix.symlink "loop1" (root // "loop2");
      let same input expected =
        let got = c input in
        if got <> expected then
          fail "canonical %S: got %S, expected %S" input got expected
      in
      (* Links expand before '..', missing components cancel, links may dangle. *)
      same (root // "unused/../out") (root // "out");
      same (root // "link/../out") (root // "here" // "out");
      same (root // "abs/inside/../x") (root // "here" // "x");
      same (root // "dangle") (root // "missing-target");
      same (root // "here/") (root // "here");
      same (root // "here/./inside/..") (root // "here");
      same (root // "here//inside") (root // "here" // "inside");
      (* A missing entry that requires a directory keeps a final separator. *)
      same (root // "missing/") (root // "missing/");
      same (root // "missing/.") (root // "missing/");
      same (root // "unused/sub/..") (root // "unused/");
      same (root // "none/other/") (root // "none/other/");
      same (root // "dirlink") (root // "unused/");
      (* Controls are literal path bytes. *)
      same (root // "new\nline\001") (root // "new\nline\001");
      (* A file used as a directory names the resolved file followed by '/.'. *)
      List.iter
        (fun p ->
          expect_error ~arg:(root // "file/.") ("canonical " ^ p) Unix.ENOTDIR (fun () ->
              c (root // p)))
        [ "file/"; "file/."; "file/.."; "file/x"; "filelink/"; "here/../file/" ];
      expect_error "loop" Unix.ELOOP (fun () -> c (root // "loop1"));
      expect_error "empty path" Unix.ENOENT (fun () -> c "");
      (* Relative paths start from the working directory. *)
      Sys.chdir (root // "here");
      same "../link/../out" (root // "here" // "out");
      same "../unused/../out" (root // "out");
      same "." (root // "here");
      same "inside/" (root // "here" // "inside");
      same "gone/" (root // "here" // "gone/"))

let reading () =
  with_root (fun root ->
      let get ?cancelled p = Host.read ?cancelled Host.unix ~max_bytes:4 p in
      write (root // "small") "abcd";
      write (root // "big") "abcde";
      Unix.mkdir (root // "dir") 0o700;
      Unix.mkfifo (root // "fifo") 0o600;
      if get (root // "small") <> "abcd" then fail "small: wrong bytes";
      (match get (root // "big") with
      | _ -> fail "big: expected Too_large"
      | exception Host.Too_large -> ());
      (* Cancellation wins before any open, even for a missing path. *)
      List.iter
        (fun p ->
          match get ~cancelled:(fun () -> true) (root // p) with
          | _ -> fail "%s: expected Cancelled" p
          | exception Host.Cancelled -> ())
        [ "missing"; "small"; "fifo"; "dir" ];
      expect_error ~arg:(root // "missing") "missing" Unix.ENOENT (fun () ->
          get (root // "missing"));
      expect_error "directory" Unix.EISDIR (fun () -> get (root // "dir"));
      expect_error "fifo" Unix.EINVAL (fun () -> get (root // "fifo")))

let collision name f =
  match f () with
  | () -> fail "%s: expected Collision" name
  | exception Host.Collision -> ()

let publishing () =
  with_root (fun root ->
      let publish ?(replace = true) p s = Host.unix.Host.publish ~replace p s in
      (* A new file is private. *)
      let fresh = root // "fresh" in
      publish fresh "one";
      if contents fresh <> "one" || perm fresh <> 0o600 then fail "fresh file";
      (* Replacement renames a new private file over the old one. *)
      let shared = root // "shared" in
      write shared "old";
      Unix.chmod shared 0o640;
      let before = inode shared in
      publish shared "new";
      if contents shared <> "new" || perm shared <> 0o600 then fail "replaced file";
      if inode shared = before then fail "replaced in place";
      (* Nonregular destinations are refused and left alone. *)
      let fifo = root // "fifo" in
      Unix.mkfifo fifo 0o600;
      collision "fifo" (fun () -> publish fifo "x");
      if (Unix.lstat fifo).Unix.st_kind <> Unix.S_FIFO then fail "fifo replaced";
      Unix.mkdir (root // "dir") 0o700;
      expect_error "directory" Unix.EISDIR (fun () -> publish (root // "dir") "x");
      expect_error "trailing slash" Unix.EISDIR (fun () ->
          publish (root // "missing/") "x");
      (* The directory requirement wins over a missing parent, which stays absent. *)
      expect_error "trailing slash, missing parent" Unix.EISDIR (fun () ->
          publish (root // "none/other/") "x");
      if Sys.file_exists (root // "none") then fail "missing parent created";
      (* The parent must already exist. *)
      expect_error ~arg:(root // "nope") "missing parent" Unix.ENOENT (fun () ->
          publish (root // "nope" // "out") "x");
      write (root // "file") "f";
      expect_error ~arg:(root // "file") "file parent" Unix.ENOTDIR (fun () ->
          publish (root // "file" // "out") "x");
      let odd = root // "new\nline" in
      publish odd "n";
      if contents odd <> "n" then fail "control in name";
      (* Content-addressed publication reuses identical bytes and refuses others. *)
      let addressed = root // "addressed" in
      publish ~replace:false addressed "same";
      publish ~replace:false addressed "same";
      collision "different bytes" (fun () -> publish ~replace:false addressed "other");
      if contents addressed <> "same" || perm addressed <> 0o600 then
        fail "addressed file";
      collision "addressed directory" (fun () ->
          publish ~replace:false (root // "dir") "x");
      (* Staging leaves nothing behind, including after refusals. *)
      let expected =
        List.sort compare
          [ "addressed"; "dir"; "fifo"; "file"; "fresh"; "new\nline"; "shared" ]
      in
      if entries root <> expected then
        fail "entries: %s" (String.concat ", " (List.map String.escaped (entries root)));
      (* A failure before the rename keeps the old file and the primary error. Root
         ignores directory permissions. *)
      if Unix.geteuid () <> 0 then (
        let locked = root // "locked" in
        Unix.mkdir locked 0o700;
        let kept = locked // "kept" in
        write kept "old";
        Unix.chmod kept 0o640;
        Unix.chmod locked 0o500;
        expect_error "read-only parent" Unix.EACCES (fun () -> publish kept "new");
        Unix.chmod locked 0o700;
        if contents kept <> "old" || perm kept <> 0o640 then fail "kept file changed";
        if entries locked <> [ "kept" ] then fail "staging left in locked directory"))

let unit_input = Input.pure ()
let artifacts = { directory = "/artifacts"; forbidden_roots = [] }

let probe ?(artifacts = artifacts) () =
  let show =
    command ~context:none ~input:unit_input ~output:Artifact
      ~examples:[ ([], "Show the value.") ]
      (doc "plain show" "Show a value.")
      (read (lazy (fun _ () () -> ok (json `Null))))
  in
  create ~name:"probe" ~version:"1" ~globals:unit_input
    ~groups:[ doc "plain" "Values." ]
    ~doctor:[ "plain"; "show" ] ~artifacts [ show ]

let references () =
  with_root (fun root ->
      let cli = probe () in
      let generated = Reference.render cli in
      let document body =
        "# Doc\n<!-- BEGIN GENERATED REF -->\n" ^ body
        ^ "<!-- END GENERATED REF -->\ntail\n"
      in
      let updated = document generated in
      let update ?host path =
        Reference.update ?host ~mode:`Write ~path ~marker:"REF" cli
      in
      (* The default host, the explicit Unix host and a host that keeps its publisher
         all retain permissions. *)
      let derived = { Host.unix with Host.now = Host.unix.Host.now } in
      List.iteri
        (fun i (host, mode) ->
          let path = root // Printf.sprintf "ref%d.md" i in
          write path (document "old\n");
          Unix.chmod path mode;
          let r = update ?host path in
          if not r.Reference.changed then fail "reference %d unchanged" i;
          if r.Reference.validation.Reference.findings <> [] then
            fail "reference %d findings" i;
          if contents path <> updated then fail "reference %d content" i;
          if perm path <> mode then fail "reference %d mode %o" i (perm path);
          (* An unchanged update writes nothing. *)
          let before = inode path in
          let r = update ?host path in
          if r.Reference.changed then fail "reference %d changed twice" i;
          if inode path <> before || perm path <> mode then
            fail "reference %d rewritten" i)
        [ (None, 0o640); (Some Host.unix, 0o604); (Some derived, 0o644) ];
      (* An injected host keeps its own publisher. *)
      let f = Testing.fixture ~files:[ ("/doc.md", document "old\n") ] () in
      let r = update ~host:(Testing.host f) "/doc.md" in
      if not r.Reference.changed then fail "fixture unchanged";
      if List.assoc "/doc.md" (Testing.files f) <> updated then fail "fixture content";
      if not (List.mem "write /doc.md" (Testing.calls f)) then fail "fixture publish";
      let seen = ref [] in
      let custom =
        {
          Host.unix with
          Host.publish = (fun ~replace p s -> seen := (replace, p, s) :: !seen);
        }
      in
      let path = root // "custom.md" in
      write path (document "old\n");
      ignore (update ~host:custom path);
      if !seen <> [ (true, path, updated) ] then fail "custom publisher";
      if contents path <> document "old\n" then fail "custom host wrote the file")

(* Containment through the real artifact policy on the Unix host. A missing
   slash-terminated directory or forbidden root keeps its final '/' from
   [canonical]. Every case runs in a fresh tree, so none changes another's
   premises, and nothing is published outside that tree. *)
let at path json = List.fold_left (fun j k -> Yojson.Basic.Util.member k j) json path

let export ~directory ~forbidden target =
  let cli = probe ~artifacts:{ directory; forbidden_roots = forbidden } () in
  run ~host:Host.unix cli [ "--json"; "plain"; "show"; "--out=" ^ target ]

let saved name (r : run_result) expected =
  if r.exit_code <> 0 then fail "%s: exit %d: %s" name r.exit_code r.stdout;
  if at [ "payload"; "artifact"; "path" ] r.envelope <> `String expected then
    fail "%s: artifact path: %s" name r.stdout;
  if contents expected <> "null\n" then fail "%s: artifact bytes" name

(* A delivery failure whose reason, with or without quoted paths, starts with
   [prefix] and ends with the publication cause. *)
let refused ~prefix name (r : run_result) cause =
  let error = at [ "error" ] r.envelope in
  if r.exit_code = 0 || at [ "code" ] error <> `String "KERNEL_OUTPUT" then
    fail "%s: expected KERNEL_OUTPUT: %s" name r.stdout;
  match at [ "why" ] error with
  | `String why
    when String.starts_with ~prefix why && String.ends_with ~suffix:(" " ^ cause) why ->
      ()
  | _ -> fail "%s: expected %S: %s" name cause r.stdout

let containment () =
  let destination = refused ~prefix:"Artifact delivery failed for \""
  and directory = refused ~prefix:"Artifact directory \"" in
  let inside =
    "destination is outside the artifact directory. --out writes only inside it, so an \
     export can never replace a project file; pass a bare filename or a path under that \
     directory."
  and forbidden_target =
    "destination is inside a forbidden root, which keeps exports out of application \
     data; choose another path inside the artifact directory."
  and forbidden_root = "is inside a forbidden root." in
  (* A missing slash-terminated directory is created and receives a child. *)
  with_root (fun root ->
      saved "child"
        (export ~directory:(root // "art/") ~forbidden:[] "x.json")
        (root // "art" // "x.json");
      if entries root <> [ "art" ] || entries (root // "art") <> [ "x.json" ] then
        fail "child: entries");
  (* The directory itself is not a destination, with or without the separator on
     the configured root. *)
  with_root (fun root ->
      destination "directory itself"
        (export ~directory:(root // "art/") ~forbidden:[] ".")
        inside;
      if entries root <> [ "art" ] || entries (root // "art") <> [] then
        fail "directory itself: entries");
  (* A sibling that shares the directory's prefix is outside. *)
  with_root (fun root ->
      destination "sibling"
        (export ~directory:(root // "art/") ~forbidden:[] (root // "art-sibling.json"))
        inside;
      if entries root <> [ "art" ] then fail "sibling: entries");
  (* A missing slash-terminated forbidden root refuses itself, with or without the
     separator, and its descendants, for the forbidden reason rather than the
     missing parent. A sibling that shares its prefix is still allowed. The
     refusals write nothing, and the allowed write comes last. *)
  with_root (fun root ->
      let export = export ~directory:(root // "art") ~forbidden:[ root // "art/forb/" ] in
      List.iter
        (fun target ->
          destination ("forbidden " ^ target) (export target) forbidden_target)
        [ "forb"; "forb/"; "forb/x.json" ];
      if entries (root // "art") <> [] then fail "forbidden: entries";
      saved "forbidden sibling" (export "forb-extra.json")
        (root // "art" // "forb-extra.json");
      if entries (root // "art") <> [ "forb-extra.json" ] then
        fail "forbidden sibling: entries");
  (* A plain forbidden root refuses a missing slash-terminated directory with the
     same name before creating it. *)
  with_root (fun root ->
      directory "forbidden directory"
        (export ~directory:(root // "forb/") ~forbidden:[ root // "forb" ] "x.json")
        forbidden_root;
      if entries root <> [] then fail "forbidden directory: entries");
  (* So does a forbidden ancestor and the filesystem root. *)
  List.iter
    (fun (name, forbidden) ->
      with_root (fun root ->
          directory name
            (export ~directory:(root // "art/") ~forbidden:(forbidden root) "x.json")
            forbidden_root;
          if entries root <> [] then fail "%s: entries" name))
    [
      ("forbidden ancestor", fun root -> [ root ]);
      ("forbidden filesystem root", fun _ -> [ "/" ]);
    ]

let () =
  canonical ();
  reading ();
  publishing ();
  references ();
  containment ()
