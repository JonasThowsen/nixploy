open Async

(** One bounded sample through the selected target account. [Observed] covers
    just the named source. [Partial] can omit rows or individual measurements.
*)
type 'a section = Observed of 'a | Partial of 'a | Unavailable

type container = {
  id : string;
  name : string;
  state : string;
  managed : bool;  (** A label claim, not verified ownership. *)
  resource_key : string option;
  project : string option;
  target : string option;
}

type service = { unit_name : string; active : string; sub : string }
type protocol = Tcp | Udp
type listener = { protocol : protocol; port : int }

type capacity = {
  cpus : int option;
  memory_total_bytes : int64 option;
  memory_available_bytes : int64 option;
}

type disk = { total_bytes : int64; available_bytes : int64 }

type t = private {
  host : string;
  project : Project_name.t;
  target : Target_name.t;
  observed_at_ms : int64;
  containers : container list section;
  system_services : service list section;
  user_services : service list section;
  listeners : listener list section;
  host_resources : capacity section;
  disk : disk section;
  storage : Podman.storage_usage section;
}

val load :
  working_directory:string -> target:Target_name.t -> t Deferred.Or_error.t
(** Requires a declared direct target and strict SSH. Individual probe failures
    produce [Unavailable] rather than diagnostics from the remote host. *)

module For_testing : sig
  val containers : string -> container list section
  val services : string -> service list section
  val listeners : string -> listener list section
end
