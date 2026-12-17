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
include Registry

let help_node = Help.help_node

module Reference = Reference

let decode_envelope = Wire.decode

include Runtime
module Testing = Testing
