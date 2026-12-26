include Protocol
module Input = Input

module Id (Domain : sig
  val name : string
end) =
struct
  type t = string

  let value = Input.id ~domain:Domain.name

  let of_string s =
    identifier s;
    s

  let to_string = Fun.id
end

module Guidance = Guidance
module Host = Host
include Command

module Ecma = struct
  type t = Ecma.t

  let encode = Ecma.encode
  let bytes = Ecma.bytes
  let data = ecma
  let structural v = structural (Ecma.encode v)
  let refuse = paired_refusal
end

include Registry

let fit_page = Fit.page
let printed_text_bytes = Response.printed_text_bytes
let is_reserved_label_line = Response.is_reserved_label_line
let help_node = Help.help_node

module Reference = Reference

let decode_envelope = Wire.decode

include Runtime
module Testing = Testing
