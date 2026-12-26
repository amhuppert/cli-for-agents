(** A single local CLI invocation. Declarations are reusable. No handler, context or file
    is accessed at registration. All sizes are serialized UTF-8 bytes. *)

type json = Yojson.Basic.t

exception Contract_error of string

module Limits : sig
  val default_output : int
  val minimum_output : int
  val outcome : int
  val summary : int
  val references : int
  val instruction : int
  val reminders : int
  val recovery : int
  val manifest : int
  val payload_examples : int
  val detail_lines : int
  val detail_bytes : int

  val page_reserve : int
  (** Bytes [fit_page] leaves for the envelope, guidance and outcome around a page. *)
end

type read
type write
type 'mode invocation

val argv : _ invocation -> string list
val render_invocation : executable:string -> _ invocation -> string
val invocation_json : _ invocation -> json

val page : ?total:int -> ?more:read invocation -> json list -> json
(** The source has already paged its data. [total] counts the whole dataset. Pass [more]
    exactly when a read can reveal another page. *)

val elide : max_bytes:int -> reveal:read invocation -> json -> json

type exit_class = Failed | Usage | Connection | Version

type error_kind = private {
  code : string;
  classification : exit_class;
  description : string;
}

val error_kind : string -> exit_class -> string -> error_kind
(** A domain error definition. Register it with [create] for the exit catalog. *)

type path_part = Key of string | Index of int
type issue = private { tag : string; detail : string; at : path_part list option }

val issue : ?path:path_part list -> string -> string -> issue

type error = private {
  kind : error_kind;
  message : string;
  why : string;
  issues : issue list;
  details : json option;
  continuation : read invocation option;
}

val error :
  ?why:string ->
  ?issues:issue list ->
  ?details:json ->
  ?continuation:read invocation ->
  error_kind ->
  string ->
  error

type outcome = private { state : string; id : string option; reason : string option }

val outcome : ?id:string -> ?reason:string -> string -> outcome

type recovery = private (string * string) list

val recovery : string * string -> (string * string) list -> recovery
(** [recovery (kind,id) rest] records actual identifiers reported by the application. *)

type operation =
  | Read_only
  | Unapplied
  | Acknowledged of recovery
  | Uncertain of recovery
  | Unacknowledged of { command_path : string; payload_hash : string option }

module Guidance : sig
  type t

  val hint : _ invocation -> string -> t
  val instruction : owner:string -> string -> t

  type 'state rule

  val reminder :
    ?evidence:string ->
    id:string ->
    commands:string list ->
    priority:int ->
    ('state -> string option) ->
    'state rule

  val steering : id:string -> commands:string list -> ('state -> t option) -> 'state rule

  type batch
  type candidate = private Reminder of int * string | Steering of t

  val candidates : batch -> (string * candidate) list

  val evaluate :
    command:string -> on_fire:(json -> unit) -> 'state rule list -> 'state -> batch
  (** Collect all matches before notifying the sink. Selection happens once, after
      release. *)

  val firings : batch -> json list
end

type data

val data : ?text:('a -> string) -> ('a -> json) -> 'a -> data
(** Only the renderer is deferred until after release. Close over immutable values. *)

val json : json -> data

val fit_page :
  ?budget:int ->
  ?total:int ->
  ?respond:(json -> data) ->
  more:bool ->
  reveal:(int -> read invocation) ->
  detail:('a -> read invocation) ->
  ('a -> json) ->
  'a list ->
  json
(** The [page] holding the longest prefix of candidate rows that fits [budget] less
    [Limits.page_reserve], including its actual continuation. Pass the output budget of the
    command, by default [Limits.default_output]. [more] tells whether the dataset continues
    after the last candidate. [reveal n] continues after the first [n] of these rows and is
    called only to measure or return a cut page.

    A row too large to fit alone becomes
    [{ "elided": true, "sourceIndex", "bytes", "reveal" }] with its zero-based index in the
    candidates and its [detail] read, which is limited to [Limits.references].

    [respond] builds the whole reply data around a page, so return [respond (fit_page ...)]
    from the handler. Both its JSON and its printed text must fit, or [Contract_error] is
    raised when not even an empty page or one elided row does. Without it the page is
    measured as [Ecma.structural], and one row is returned even if it does not fit.
    [respond] must be deterministic, and adding rows or a continuation must never shrink its
    result. *)

val printed_text_bytes : string -> int
(** UTF-8 size of a handler's primary text as delivery prints it: without trailing
    whitespace, with reserved labels quoted, and with the final line feed of a nonempty
    body. The envelope, guidance and other protocol lines are not counted. *)

val is_reserved_label_line : string -> bool
(** Whether a line begins with a delivery-owned label such as [hint:], ignoring case and
    leading whitespace. Delivery prints [| ] before such a line. *)

type success
type refusal

(** Opt-in reply data and domain refusals with the bytes of JavaScript [JSON.stringify].
    Checked data can hold isolated UTF-16 code units, for example in strings decoded from
    JSON text. Ordinary [data] and [json] keep their strict checks and writer. *)
module Ecma : sig
  type t
  (** A checked value together with its compact UTF-8 JSON bytes. *)

  val encode : json -> t
  (** Check and encode a value. The caller supplies object members in JavaScript
      enumeration order. Member and array order are kept, never sorted. Names must be
      unique within each object. An [`Int] must be a safe integer, at most [2^53 - 1] in
      magnitude. A [`Float] must be finite and prints as ECMAScript [Number::toString],
      with either zero as [0].

      Names and strings must be valid UTF-8, with one exception: a complete three-byte
      WTF-8 sequence from [ED A0 80] to [ED BF BF] stands for one isolated code unit from
      U+D800 to U+DFFF. A high unit directly followed by a low unit spells a pair
      noncanonically and is refused, as is every other malformed or truncated sequence. A
      supplementary character uses its ordinary four-byte form.

      Escapes follow [JSON.stringify]. The quotation mark, backslash, backspace, form
      feed, line feed, carriage return and tab use their short escapes. Other C0 controls
      and every isolated unit use a lowercase six-byte [\u] escape. Slash, DEL, C1
      controls, U+2028 and U+2029 stay literal. Any violation raises [Contract_error]. *)

  val bytes : t -> string
  (** The verified JSON bytes, without a final LF. *)

  val data : text:string -> t -> data
  (** Reply data whose JSON form is exactly [bytes t] and whose text rendering is [text].
      Both [data] and [structural] use checked values and skip the ordinary reply check.
      [text] keeps the ordinary text checks, so it must already be printable text.

      [Reply.data] and [run_result.envelope] carry the checked value itself. Its strings
      can therefore hold isolated units in their internal three-byte form. Delivered bytes
      never do. An envelope carrying these data, inline, spilled or as a binary receipt
      summary, is written whole by the same encoder before its size is measured. An
      explicit JSON data export contains [bytes t] and a final LF. *)

  val structural : json -> data
  (** Reply data checked and encoded exactly as by [encode], with the same JSON form and
      delivery as [data]. The deferred text rendering is that of
      [JSON.stringify(value, null, 2)] without a final LF, written by the same encoder in
      supplied order. Each row of a nonempty array or object is on its own LF-separated
      line, indented two spaces per depth, with [": "] after a name. Empty arrays and
      objects stay [[]] and [{}]. Numbers, escapes and isolated units are as in [encode],
      so DEL, C1 controls, U+2028 and U+2029 stay literal in the text.

      The text then receives the ordinary primary checks, in JSON mode too. Text that
      fails them, for example because of a literal DEL, C1 control or line separator,
      gives [KERNEL_OUTPUT] with ["Primary rendering failed."] and exit status 1. The
      checked data stay in the payload and a binary reply still delivers its bytes. *)

  val refuse : error -> refusal
  (** The refusal of [refuse error] in the details-first layout of a domain error. The
      error keeps its own catalog check. In the JSON error member its [message], supplied
      [details], own nonempty [issues], [why], [code] and [exitClass] come first, in that
      order, and the usual remaining members follow. Without its own issues the issues
      member keeps its usual trailing position. Each of the error's own issues is written
      as [code], optional [path], then [message], also where a compact receipt lists it.
      Issues added by guidance or the library keep their usual member order. A compact
      error keeps its usual projection.

      The whole JSON envelope, and the compact text of a printed [details:] line before
      the usual line separator escaping, use the [encode] writer, so DEL stays literal.
      Every other reply keeps the usual layout and writer. *)
end

type reply = (success, refusal) result

module Reply : sig
  val data : reply -> json option
  (** For [Ecma.data] and [Ecma.structural], strings can hold isolated units in their
      internal WTF-8 form. *)

  val outcome : reply -> outcome option
  val error : reply -> error option
  val issues : reply -> issue list

  val guided : reply -> bool
  (** Whether the handler gave a hint or an instruction. *)
end

val ok : ?guidance:Guidance.t -> ?outcome:outcome -> ?issues:issue list -> data -> reply

val binary :
  ?guidance:Guidance.t ->
  ?outcome:outcome ->
  ?issues:issue list ->
  basename:string ->
  media_type:string ->
  summary:data ->
  string ->
  reply

val refuse : ?guidance:Guidance.t -> ?outcome:outcome -> ?data:data -> error -> refusal

type commit =
  | Applied of recovery * reply
  | Not_applied of refusal
  | Unknown of recovery * refusal

type 'a prepared

val prepared :
  ?preview:json ->
  ?text:string ->
  ?guidance:Guidance.t ->
  ?outcome:outcome ->
  'a ->
  'a prepared
(** [text] is what the validation twin prints for the preview in a text reply. *)

module Host : sig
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
  (** Artifact delivery makes every filesystem decision on the result of [canonical],
      never on a lexically normalized path. [canonical] returns an absolute path. It must
      follow symlinks even through missing components and keep a final [/] when a missing
      result must be a directory. A nondirectory used as a directory raises [ENOTDIR].

      [publish ~replace path bytes] takes a canonical path, writes exactly [bytes] and is
      atomic. A path ending in [/] raises [EISDIR]. A missing parent raises [ENOENT]. With
      [replace:true] a regular file is replaced or a missing entry created, a directory
      raises [EISDIR] and any other existing entry raises [Collision]. With
      [replace:false] identical existing bytes are kept and anything else, including a
      directory, raises [Collision]. Delivery replaces only for an explicit [--out].
      Content-addressed artifacts never replace. *)

  exception Collision
  exception Cancelled

  val unix : t
  (** The local filesystem. OS failures raise [Unix.Unix_error] with the actual error.

      [canonical] returns an absolute path. It follows each relative or absolute symlink,
      including a dangling final one, before interpreting a following [..], and gives
      existing components their real spelling. A missing component cancels through a
      following [..]. When a missing result must be a directory, because its last
      component, possibly from a link target, is empty, [.] or [..], the result ends in
      [/]. An existing nondirectory followed by any component, including a final [/], [.]
      or [..], raises [ENOTDIR] whose argument is the resolved file followed by [/.]. More
      than 40 links raise [ELOOP]. Control characters are ordinary path bytes. The empty
      path raises [ENOENT].

      [read_file] checks cancellation before opening a path and then reads as [read]
      describes. It opens without blocking, refuses a directory with [EISDIR] and any
      other nonregular file with [EINVAL], and raises the open error otherwise.

      [publish] takes a canonical path. A path ending in [/] raises [EISDIR]. The parent
      must already exist and is never created. Its absence raises [ENOENT], or [ENOTDIR]
      for a nondirectory, naming the parent. The bytes go to a private exclusive
      close-on-exec staging file beside the destination, written in full through a
      descriptor, given its final mode, synchronized and closed. With [replace:true] that
      file is renamed over a regular file or into a missing entry with mode 0600. A
      directory raises [EISDIR] and any other existing entry raises [Collision], both
      before staging. With [replace:false] the staged file is hard-linked into place,
      existing identical bytes are kept and anything else raises [Collision]. The parent
      directory is then synchronized. A failure before the rename or link leaves the
      destination as it was, removes the staging file and raises the original exception. A
      later failure cannot be rolled back. There are no locks or retries. *)

  val now : t -> float

  val sleep : t -> cancelled:(unit -> bool) -> float -> unit
  (** Clock and sleep use seconds. A cancelled sleep returns early. *)

  val read : ?cancelled:(unit -> bool) -> t -> max_bytes:int -> string -> string
  (** Read a bounded file or [-] for stdin. Raises [Too_large] on overflow and [Cancelled]
      once [cancelled] returns true. *)

  exception Too_large
end

type policy = { directory : string; forbidden_roots : string list }
(** Containment checks ignore trailing separators on [directory] and each of
    [forbidden_roots], except that [/] contains every absolute path. A root contains
    itself, with or without trailing separators, and its descendants, never a sibling that
    merely shares its prefix.

    All paths must be text. Delivery resolves [directory], then the forbidden roots, and
    creates the directory only when missing and outside every forbidden root. An explicit
    [--out] is absolute or relative to that directory. Its resolved destination must be a
    strict descendant outside every forbidden root, with an existing parent, and replaces
    an ordinary file there, including through a link. An explicit basename starting with
    64 lowercase hexadecimal digits and a hyphen is refused, as are a destination that is
    not printable text and a manifest over [Limits.manifest] bytes. An automatic artifact
    is named by the SHA-256 of its bytes, reuses identical bytes and refuses anything
    else. Without a policy, an automatic overflow omits its detail without another
    failure. *)

type source = Argument | Flag | Global | Payload
type origin = { source : source; name : string; path : string }

type 'g request = {
  globals : 'g;
  env : string -> string option;
  host : Host.t;
  cancelled : unit -> bool;
  input_files : origin list;
  read : string list -> read invocation;
  write : string list -> write invocation;
}

type report = {
  command_path : string;
  validation : bool;
  operation : operation;
  result : reply;
}

type ('g, 'app) context

val none : ('g, unit) context

val context :
  ?release:('app -> unit) ->
  ?guidance:('g request -> 'app -> report -> Guidance.batch) ->
  ?artifacts:('g request -> 'app -> report -> policy) ->
  ('g request -> ('app, error) result) ->
  ('g, 'app) context
(** Only the selected provider runs. Guidance and policy callbacks see the live
    application after the operation. Release runs exactly once for each successful
    acquisition. A failing resolver affects only responses that need artifact storage. *)

module Input : sig
  type 'a t
  type 'a value
  type 'a field

  val pure : 'a -> 'a t
  val ( let+ ) : 'a t -> ('a -> 'b) -> 'b t
  val ( and+ ) : 'a t -> 'b t -> ('a * 'b) t
  val string : ?min_length:int -> ?max_length:int -> unit -> string value
  val integer : ?min:int -> ?max:int -> unit -> int value
  val bool : bool value
  val enum : (string * 'a) list -> 'a value

  val pattern : description:string -> string -> string value
  (** An unanchored search with ECMAScript Unicode semantics. The portable subset accepts
      printable ASCII literals, dot, character classes and ranges without escapes or
      nested brackets, escaped syntax characters, digit, word and whitespace escapes with
      their complements, optional start and end anchors, and greedy quantifiers with
      explicit counts from 1 to 255. Other syntax raises [Contract_error] at declaration.
  *)

  val matching : description:string -> pattern:string -> (string -> bool) -> string value
  (** Tokens the predicate accepts. Help prints [pattern], the same rule as a regular
      expression in the syntax a reader knows. *)

  val url : string value
  (** Require an ASCII scheme and colon, and reject whitespace and controls. HTTP, HTTPS,
      FTP, WS and WSS also require a nonempty authority after two slashes. A nonempty
      authority needs a host or bracketed IPv6 address, with optional credentials and
      decimal port up to 65535. *)

  val id : domain:string -> string value
  val file : max_bytes:int -> string value
  val arg : string -> string -> 'a value -> 'a field

  val flag :
    ?secret:bool ->
    ?env:string ->
    ?file_max:int ->
    string ->
    string ->
    'a value ->
    'a field
  (** [env] implies a secret string. [file_max] adds an exclusive [--name-file] form. *)

  val required : 'a field -> 'a t
  val optional : 'a field -> 'a option t

  val default : string -> 'a field -> 'a t
  (** Supply defaults in command-line spelling, validated at declaration. *)

  val many : ?required:bool -> 'a field -> 'a list t
  val passthrough : string list t
end

(** Give each identifier domain its own type. For example,
    [module Note_id = Id (struct let name = "note" end)] makes
    [Input.arg "id" "Note ID." Note_id.value] a [Note_id.t Input.field]. *)
module Id (_ : sig
  val name : string
end) : sig
  type t = private string

  val of_string : string -> t
  val to_string : t -> string
  val value : t Input.value
end

type section = Paragraphs of string * string list | Bullets of string * string list
type doc

val doc :
  ?description:string ->
  ?related:(string * string) list ->
  ?skills:(string * string) list ->
  ?sections:section list ->
  ?dynamic:bool ->
  string ->
  string ->
  doc

type output =
  | Bounded
  | Artifact
  | Binary
      (** Every read and every [Artifact] or [Binary] command declares [--out]. A bounded
          write declares it only when it takes a payload, and then refuses it and names
          its validation twin. Resolution permits a bounded destination only for an
          artifact-eligible selection or, through the runtime, a JSON read, which a twin
          is. *)

type presentation = Query | Outcome
type 'a payload

val payload :
  ?schema:string list ->
  ?text_input:string * string * string ->
  ?combined_why:string ->
  max_bytes:int ->
  examples:(json * string) list ->
  (json -> ('a, issue list) result) Lazy.t ->
  'a payload
(** [text_input] is a flag name, JSON object field and help description. [schema] is the
    argv of a read that prints the schema. [combined_why] explains a schema refusal only
    when the caller combined a payload file with the separate text input. *)

type ('g, 'app, 'i) action
type ('g, 'app, 'i) handler = 'g request -> 'app -> 'i -> reply
type 'a level

val level : ?selectors:string list -> ?artifact:bool -> string -> 'a Lazy.t -> 'a level

val read :
  ?presentation:presentation ->
  ?levels:('g, 'app, 'i) handler level list ->
  ('g, 'app, 'i) handler Lazy.t ->
  ('g, 'app, 'i) action

val write : ('g request -> 'app -> 'i -> commit) Lazy.t -> ('g, 'app, 'i) action

val payload_read :
  ?presentation:presentation ->
  ?levels:('g request -> 'app -> 'i -> 'p -> reply) level list ->
  'p payload ->
  ('g request -> 'app -> 'i -> 'p -> reply) Lazy.t ->
  ('g, 'app, 'i) action

val mutation :
  check:string ->
  'p payload ->
  prepare:('g request -> 'app -> 'i -> 'p -> ('v prepared, refusal) result) Lazy.t ->
  commit:('g request -> 'app -> 'i -> hash:string -> 'v -> commit) Lazy.t ->
  ('g, 'app, 'i) action
(** The twin and write share decoding and preparation. Each write prepares again. The
    opaque prepared value never enters JSON or the twin's response. *)

type 'g command

val command :
  ?output:output ->
  ?failure_detail:int ->
  ?max_bytes:int ->
  context:('g, 'app) context ->
  input:'i Input.t ->
  examples:(string list * string) list ->
  doc ->
  ('g, 'app, 'i) action ->
  'g command
(** Each example supplies tokens after the command path and a rationale.

    [failure_detail] is a nonnegative safe integer inline allowance in UTF-8 bytes for the
    printed body of a failed text reply, which then has no line limit. Without it the body
    holds at most four lines and 2,048 bytes. A body beyond its limit is saved whole, and
    the inline excerpt keeps what fits. Either way at most four secondary failures print
    individually.

    [max_bytes] replaces the output budget of the CLI for the replies of this command, but
    not for its help or for refused arguments. *)

type flow = { id : string; steps : (string * string) list }
type help_context

val help_context :
  ?deadline_ms:int ->
  ?max_blocks:int ->
  max_bytes:int ->
  (path:string ->
  env:(string -> string option) ->
  cancelled:(unit -> bool) ->
  string list) ->
  help_context

type 'g cli

val create :
  ?description:string ->
  ?groups:doc list ->
  ?flows:flow list ->
  ?errors:error_kind list ->
  ?documentation:string ->
  ?help_context:help_context ->
  ?artifacts:policy ->
  ?max_bytes:int ->
  ?on_conflict:(json -> unit) ->
  name:string ->
  version:string ->
  globals:'g Input.t ->
  doctor:string list ->
  'g command list ->
  'g cli
(** [doctor] must resolve to a read. Supply a static artifact policy or a context
    resolver. Without a static policy, paths without a resolver can only omit oversized
    data with a diagnostic. Configuring guidance requires [on_conflict]. Invocation
    constructors take argv excluding the executable, reject secrets and never perform I/O.
*)

val read_invocation : 'g cli -> string list -> read invocation
val write_invocation : 'g cli -> string list -> write invocation
val help_node : 'g cli -> string -> json

module Reference : sig
  type problem =
    | Missing_root
    | Outside_root
    | Missing_file
    | Invalid_reference
    | Invalid_example of issue list

  type finding = { command : string; reference : string; problem : problem }
  type validation = { checked : int; findings : finding list }

  type update = {
    validation : validation;
    changed : bool;
    generated_bytes : int;
    document_bytes : int;
    max_bytes : int;
  }

  val render : ?commands:string list -> 'g cli -> string
  val validate : ?host:Host.t -> ?commands:string list -> 'g cli -> validation

  val update :
    ?host:Host.t ->
    ?commands:string list ->
    ?max_bytes:int ->
    mode:[ `Check | `Write ] ->
    path:string ->
    marker:string ->
    'g cli ->
    update
  (** With [`Write], a changed document is replaced atomically. When [host] keeps the
      publisher of [Host.unix], including the default, the replacement uses that same
      publisher but keeps the document's permission bits instead of mode 0600. Any other
      host's [publish] is called with [replace:true]. An unchanged document is never
      written. *)
end

type format = Text | Json

type run_result = { stdout : string; stderr : string; exit_code : int; envelope : json }
(** [envelope] is the structured response. With [Ecma.data] or [Ecma.structural] its
    strings can hold isolated units in their internal WTF-8 form, while [stdout], [stderr]
    and artifacts hold only their escapes. *)

val decode_envelope : string -> (json, string) result
(** Validate untrusted JSON, including operation, recovery, error and artifact
    correlations. As in [run_result], escaped isolated units in reply data are represented
    internally as WTF-8. Input bytes must be valid UTF-8. Decoding grants no filesystem or
    command authority. *)

val run :
  ?host:Host.t ->
  ?env:(string -> string option) ->
  ?cancelled:(unit -> bool) ->
  'g cli ->
  string list ->
  run_result

(** What [main] reports when a command's reply unexpectedly exceeds the inline budget. *)
module Spill : sig
  type t = {
    command_path : string;  (** The resolved path, a validation twin's own path. *)
    level : string option;  (** The selected detail level's name. *)
    format : format;
    inline_bytes : int;
        (** UTF-8 bytes of the attempted inline reply, including line feeds. *)
    max_bytes : int;  (** The output budget of the command. *)
  }
end

val main : ?on_spill:(Spill.t -> unit) -> ?argv:string list -> 'g cli -> 'a
(** Run [argv], by default [Sys.argv] without the executable, drain output once and exit.
    SIGINT and SIGTERM request cooperative cancellation. Interrupted and short writes
    resume. A reader that has gone counts as delivered. Any other write failure turns exit
    0 into 1.

    [on_spill] is called at most once, after the reply is final and before anything is
    written, when all of these hold: the attempted inline reply exceeds the budget, the
    reply has no binary body, [--out] was not given, and the output was unplanned. Output
    is planned when the selected level is artifact-eligible or, with no selected level,
    the command declares [Artifact]. A validation twin's output is never planned. Failed
    replies, a missing artifact policy and a failed save still qualify; exceeding only the
    text diagnostic limit does not. Exceptions from [on_spill] are ignored and never
    change the reply, its publication or the exit code. The record carries no argument
    values or file paths. *)

module Testing : sig
  type fixture

  val fixture :
    ?files:(string * string) list ->
    ?directories:string list ->
    ?stdin:string ->
    unit ->
    fixture
  (** An in-memory host with no links. Its [canonical], [kind], [ensure] and [publish]
      follow the [Host.t] contract on the supplied files and directories, without disk
      access. *)

  val host : fixture -> Host.t
  val calls : fixture -> string list
  val files : fixture -> (string * string) list
  val advance : fixture -> float -> unit

  type observation = { output : run_result; events : json list }

  val run :
    ?host:Host.t ->
    ?env:(string -> string option) ->
    ?cancelled:(unit -> bool) ->
    format:format ->
    'g cli ->
    string list ->
    observation

  val expect_bounded : ?max_bytes:int -> run_result -> unit
  val expect_lazy : observation -> unit

  type exception_fields = { reason : string; extra : string list; remove_when : string }

  type disclosure = {
    command : string;
    text : run_result;
    json : run_result;
    text_fields : string list;
    json_fields : string list;
    exception_fields : exception_fields option;
  }

  val expect_disclosure_parity :
    ?satisfied:string list -> 'g cli -> disclosure list -> unit

  type pair = { as_text : observation; as_json : observation }

  type spill = {
    inline : observation;
    spilled : observation;
    budget : int;
    expected : string;
    saved : string;
  }

  type default_run = { path : string; default : pair }

  type default_level = {
    runs : default_run list;
        (** One worst-case run in both formats, at its default selection, for each query
            that declares no [output]. *)
    unverified : string list;  (** Such queries whose worst-case run is still owed. *)
  }

  type fixtures = {
    offline_paths : unit -> observation list;
    schema_issues : unit -> pair * issue list;
    conflict : unit -> pair;
    page : unit -> observation * read invocation * int;
    shell : unit -> observation * string * read invocation;
    unicode : unit -> spill;
    recovery : unit -> pair * operation * string;
    default_level : unit -> default_level;
  }

  val contract_fixtures : 'g cli -> fixtures
  (** Exercise the supplied registry's offline routes and six isolated controls. Override
      the callbacks with your own scenarios for application coverage. The library cannot
      know an application's worst-case inputs, so [default_level] is empty and its case
      names every bounded query default still unproven. *)

  val contract_tests : 'g cli -> fixtures -> (string * (unit -> unit)) list
end
