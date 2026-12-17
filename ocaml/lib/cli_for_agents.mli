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

type success
type refusal
type reply = (success, refusal) result

module Reply : sig
  val data : reply -> json option
  val outcome : reply -> outcome option
  val error : reply -> error option
  val issues : reply -> issue list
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
  ?preview:json -> ?guidance:Guidance.t -> ?outcome:outcome -> 'a -> 'a prepared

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
  (** [canonical] must resolve symlinks even in paths with missing components. [publish]
      is atomic. With [replace:false] it may reuse identical bytes and must raise
      [Collision] for different bytes. *)

  exception Collision
  exception Cancelled

  val unix : t
  val now : t -> float

  val sleep : t -> cancelled:(unit -> bool) -> float -> unit
  (** Clock and sleep use seconds. A cancelled sleep returns early. *)

  val read : ?cancelled:(unit -> bool) -> t -> max_bytes:int -> string -> string
  (** Read a bounded file or [-] for stdin. Raises [Too_large] on overflow. *)

  exception Too_large
end

type policy = { directory : string; forbidden_roots : string list }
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
  (** Patterns use OCaml [Str] syntax and match the entire token. *)

  val url : string value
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

type output = Bounded | Artifact | Binary
type presentation = Query | Outcome
type 'a payload

val payload :
  ?schema:string list ->
  ?text_input:string * string * string ->
  max_bytes:int ->
  examples:(json * string) list ->
  (json -> ('a, issue list) result) Lazy.t ->
  'a payload
(** [text_input] is a flag name, JSON object field and help description. [schema] is the
    argv of a read that prints the schema. *)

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
  context:('g, 'app) context ->
  input:'i Input.t ->
  examples:(string list * string) list ->
  doc ->
  ('g, 'app, 'i) action ->
  'g command
(** Each example supplies tokens after the command path and a rationale. *)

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
end

type format = Text | Json
type run_result = { stdout : string; stderr : string; exit_code : int; envelope : json }

val decode_envelope : string -> (json, string) result
(** Validate untrusted JSON, including operation, recovery, error and artifact
    correlations. Decoding grants no filesystem or command authority. *)

val run :
  ?host:Host.t ->
  ?env:(string -> string option) ->
  ?cancelled:(unit -> bool) ->
  'g cli ->
  string list ->
  run_result

val main : 'g cli -> 'a
(** Run [Sys.argv], drain output once and exit. SIGINT and SIGTERM request cooperative
    cancellation. *)

module Testing : sig
  type fixture

  val fixture :
    ?files:(string * string) list ->
    ?directories:string list ->
    ?stdin:string ->
    unit ->
    fixture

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

  type fixtures = {
    offline_paths : unit -> observation list;
    schema_issues : unit -> pair * issue list;
    conflict : unit -> pair;
    page : unit -> observation * read invocation * int;
    shell : unit -> observation * string * read invocation;
    unicode : unit -> spill;
    recovery : unit -> pair * operation * string;
  }

  val contract_fixtures : 'g cli -> fixtures
  (** Exercise the supplied registry's offline routes and six isolated controls. Override
      the callbacks with your own scenarios for application coverage. *)

  val contract_tests : 'g cli -> fixtures -> (string * (unit -> unit)) list
end
