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

let within root path =
  path = root || String.starts_with ~prefix:(if root = "/" then "/" else root ^ "/") path

(* Expand each symlink before interpreting the next '..'. realpath alone
   cannot check a missing directory or a dangling link before creation. *)
let resolve ~cwd ~link path =
  let rec walk hops base = function
    | [] -> base
    | ("" | ".") :: tail -> walk hops base tail
    | ".." :: tail -> walk hops (Filename.dirname base) tail
    | part :: tail -> (
        let next = Filename.concat base part in
        match link next with
        | None -> walk hops next tail
        | Some target ->
            if hops >= 40 then raise (Unix.Unix_error (Unix.ELOOP, "readlink", next));
            walk (hops + 1)
              (if Filename.is_relative target then base else "/")
              (String.split_on_char '/' target @ tail))
  in
  text path;
  walk 0 (if Filename.is_relative path then cwd else "/") (String.split_on_char '/' path)

let canonical path =
  resolve ~cwd:(Sys.getcwd ())
    ~link:(fun p ->
      try Some (Unix.readlink p)
      with Unix.Unix_error ((Unix.ENOENT | Unix.EINVAL), _, _) -> None)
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

let publish ~replace path content =
  let tmp, oc =
    Filename.open_temp_file ~temp_dir:(Filename.dirname path) ~mode:[ Open_binary ]
      ".cli-" ".tmp"
  in
  Fun.protect
    ~finally:(fun () ->
      close_out_noerr oc;
      try Unix.unlink tmp with Unix.Unix_error (Unix.ENOENT, _, _) -> ())
    (fun () ->
      output_string oc content;
      flush oc;
      Unix.fsync (Unix.descr_of_out_channel oc);
      close_out oc;
      if replace then (
        Unix.chmod tmp ((Unix.stat path).st_perm land 0o777);
        Unix.rename tmp path)
      else
        try Unix.link tmp path
        with Unix.Unix_error (Unix.EEXIST, _, _) ->
          let identical =
            try
              kind path = File
              && read_file
                   ~cancelled:(fun () -> false)
                   ~max_bytes:(String.length content) path
                 = content
            with Too_large -> false
          in
          if not identical then raise Collision)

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
