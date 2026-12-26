open Protocol

exception Too_large
exception Collision
exception Cancelled

type kind = Missing | File | Directory | Other

type t = {
  read_file : cancelled:(unit -> bool) -> max_bytes:int -> string -> string;
  canonical : string -> string;
  kind : string -> kind;
  ensure : string -> unit;
  publish : replace:bool -> string -> string -> unit;
  now : unit -> float;
  sleep : cancelled:(unit -> bool) -> float -> unit;
}

let check_cancelled f = if f () then raise Cancelled
let now h = h.now ()
let sleep h ~cancelled seconds = h.sleep ~cancelled seconds

let read ?(cancelled = fun () -> false) h ~max_bytes path =
  natural max_bytes;
  h.read_file ~cancelled ~max_bytes path

(* Local delta. Trailing separators on a root are ignored, except that the
   filesystem root stays "/". A path spelled as the root plus separators then
   already starts with the root and "/". *)
let trim root =
  let n = ref (String.length root) in
  while !n > 1 && root.[!n - 1] = '/' do
    decr n
  done;
  String.sub root 0 !n

let within root path =
  let root = trim root in
  path = root || String.starts_with ~prefix:(if root = "/" then "/" else root ^ "/") path

type entry = Absent | Link of string | Dir | Nondir

(* Expand each symlink before interpreting the next '..'. realpath alone
   cannot check a missing directory or a dangling link before creation.

   Local delta. [pending] holds missing components, newest first, which a later
   '..' cancels without a lookup. A missing result whose last component was
   empty, '.' or '..' keeps a final '/' so publication can refuse it. An existing
   nondirectory followed by any component fails before the walk continues.
   [real] gives the spelling of an existing path. *)
let walk ~cwd ~lookup ~real path =
  let rec go hops base pending dir = function
    | [] ->
        let base = real base in
        if pending = [] then base
        else
          let p = List.fold_left Filename.concat base (List.rev pending) in
          if dir then p ^ "/" else p
    | ("" | ".") :: tail -> go hops base pending true tail
    | ".." :: tail -> (
        match pending with
        | _ :: rest -> go hops base rest true tail
        | [] -> go hops (Filename.dirname base) [] true tail)
    | part :: tail when pending <> [] -> go hops base (part :: pending) false tail
    | part :: tail -> (
        let next = Filename.concat base part in
        match lookup next with
        | Absent -> go hops base [ part ] false tail
        | Dir -> go hops next [] false tail
        | Nondir when tail = [] -> go hops next [] false tail
        | Nondir -> raise (Unix.Unix_error (Unix.ENOTDIR, "lstat", real next ^ "/."))
        | Link target ->
            if hops >= 40 then raise (Unix.Unix_error (Unix.ELOOP, "readlink", next));
            go (hops + 1)
              (if Filename.is_relative target then base else "/")
              [] false
              (String.split_on_char '/' target @ tail))
  in
  go 0
    (if Filename.is_relative path then cwd else "/")
    [] false
    (String.split_on_char '/' path)

(* The in-memory fixture spells its initial paths and reads this way,
   treating every component that is not a link as an existing directory. Its
   host walks its actual files and directories with [walk]. *)
let resolve ~cwd ~link path =
  text path;
  walk ~cwd ~real:Fun.id
    ~lookup:(fun p -> match link p with Some target -> Link target | None -> Dir)
    path

let canonical path =
  if path = "" then raise (Unix.Unix_error (Unix.ENOENT, "realpath", path));
  walk ~cwd:(Sys.getcwd ()) ~real:Unix.realpath
    ~lookup:(fun p ->
      match (Unix.lstat p).Unix.st_kind with
      | Unix.S_LNK -> Link (Unix.readlink p)
      | Unix.S_DIR -> Dir
      | _ -> Nondir
      | exception Unix.Unix_error (Unix.ENOENT, _, _) -> Absent)
    path

let kind path =
  try
    match (Unix.stat path).st_kind with
    | Unix.S_REG -> File
    | S_DIR -> Directory
    | _ -> Other
  with Unix.Unix_error (Unix.ENOENT, _, _) -> Missing

let rec ensure path =
  match kind path with
  | Directory -> ()
  | Missing -> (
      ensure (Filename.dirname path);
      try Unix.mkdir path 0o700
      with Unix.Unix_error (Unix.EEXIST, _, _) when kind path = Directory -> ())
  | _ -> raise (Unix.Unix_error (Unix.ENOTDIR, "mkdir", path))

let read_fd ~cancelled ~max_bytes fd =
  let chunk = Bytes.create 8192 in
  let b = Buffer.create (min 8192 max_bytes) in
  let rec loop () =
    check_cancelled cancelled;
    let remaining = max_bytes - Buffer.length b in
    match Unix.select [ fd ] [] [] 0.05 with
    | (exception Unix.Unix_error (Unix.EINTR, _, _)) | [], _, _ -> loop ()
    | _ -> (
        match Unix.read fd chunk 0 (min 8192 (remaining + 1)) with
        | exception Unix.Unix_error (Unix.EINTR, _, _) -> loop ()
        | 0 -> Buffer.contents b
        | n when n > remaining -> raise Too_large
        | n ->
            Buffer.add_subbytes b chunk 0 n;
            loop ())
  in
  loop ()

let read_file ~cancelled ~max_bytes path =
  check_cancelled cancelled;
  if path = "-" then read_fd ~cancelled ~max_bytes Unix.stdin
  else
    let fd = Unix.openfile path [ O_RDONLY; O_NONBLOCK; O_CLOEXEC ] 0 in
    Fun.protect
      ~finally:(fun () -> Unix.close fd)
      (fun () ->
        let stat = Unix.fstat fd in
        if stat.st_kind <> Unix.S_REG then
          raise
            (Unix.Unix_error
               ( (if stat.st_kind = Unix.S_DIR then Unix.EISDIR else Unix.EINVAL),
                 "read",
                 path ));
        if stat.st_size > max_bytes then raise Too_large;
        read_fd ~cancelled ~max_bytes fd)

(* Local delta. Publication stages through Unix descriptors so every OS failure
   stays a [Unix.Unix_error]. *)
let stage dir =
  let rng = Random.State.make_self_init () in
  let rec attempt n =
    let name =
      Filename.concat dir
        (Printf.sprintf ".cli-%d-%08x.tmp" (Unix.getpid ()) (Random.State.bits rng))
    in
    match Unix.openfile name [ O_WRONLY; O_CREAT; O_EXCL; O_CLOEXEC ] 0o600 with
    | fd -> (name, fd)
    | exception Unix.Unix_error (Unix.EEXIST, _, _) when n < 100 -> attempt (n + 1)
  in
  attempt 1

let rec write_all fd s off =
  if off < String.length s then
    match Unix.single_write_substring fd s off (String.length s - off) with
    | n -> write_all fd s (off + n)
    | exception Unix.Unix_error (Unix.EINTR, _, _) -> write_all fd s off

let sync_directory dir =
  let fd = Unix.openfile dir [ O_RDONLY; O_CLOEXEC ] 0 in
  Fun.protect
    ~finally:(fun () -> try Unix.close fd with Unix.Unix_error _ -> ())
    (fun () -> Unix.fsync fd)

let identical path content =
  try
    kind path = File
    && read_file ~cancelled:(fun () -> false) ~max_bytes:(String.length content) path
       = content
  with Too_large -> false

(* Both modes require the parent to exist and write a private staged file
   beside the destination. Replacement renames it over a regular file or into a
   missing entry. Content addressing links it and keeps identical bytes. Only
   [preserve] keeps the permission bits of a replaced regular file. *)
let commit ~replace ~preserve path content =
  if String.ends_with ~suffix:"/" path then
    raise (Unix.Unix_error (Unix.EISDIR, "open", path));
  let dir = Filename.dirname path in
  if (Unix.stat dir).Unix.st_kind <> Unix.S_DIR then
    raise (Unix.Unix_error (Unix.ENOTDIR, "stat", dir));
  let existing =
    match Unix.lstat path with
    | st -> Some st
    | exception Unix.Unix_error (Unix.ENOENT, _, _) -> None
  in
  let mode =
    match existing with
    | Some { Unix.st_kind = Unix.S_REG; st_perm; _ } when preserve -> st_perm land 0o777
    | _ -> 0o600
  in
  (if replace then
     match existing with
     | None | Some { Unix.st_kind = Unix.S_REG; _ } -> ()
     | Some { Unix.st_kind = Unix.S_DIR; _ } ->
         raise (Unix.Unix_error (Unix.EISDIR, "rename", path))
     | Some _ -> raise Collision);
  let tmp, fd = stage dir in
  let fd = ref (Some fd) and staged = ref true in
  let close () =
    match !fd with
    | None -> ()
    | Some d ->
        fd := None;
        Unix.close d
  in
  let cleanup () =
    (try close () with Unix.Unix_error _ -> ());
    if !staged then try Unix.unlink tmp with Unix.Unix_error _ -> ()
  in
  match
    let d = Option.get !fd in
    (* The final mode applies only after the private file holds every byte. *)
    write_all d content 0;
    Unix.fchmod d mode;
    Unix.fsync d;
    close ();
    (if replace then (
       Unix.rename tmp path;
       staged := false)
     else
       match Unix.link tmp path with
       | () -> ()
       | exception Unix.Unix_error (Unix.EEXIST, _, _) ->
           if not (identical path content) then raise Collision);
    sync_directory dir
  with
  | () -> cleanup ()
  | exception e ->
      let trace = Printexc.get_raw_backtrace () in
      cleanup ();
      Printexc.raise_with_backtrace e trace

let publish ~replace path content = commit ~replace ~preserve:false path content

(* Reference updates keep the replaced file's permission bits. *)
let rewrite path content = commit ~replace:true ~preserve:true path content

let unix =
  {
    read_file;
    canonical;
    kind;
    ensure;
    publish;
    now = Unix.gettimeofday;
    sleep =
      (fun ~cancelled seconds ->
        let until = Unix.gettimeofday () +. seconds in
        let rec wait () =
          let left = until -. Unix.gettimeofday () in
          if left > 0. && not (cancelled ()) then (
            Unix.sleepf (min 0.05 left);
            wait ())
        in
        wait ());
  }
