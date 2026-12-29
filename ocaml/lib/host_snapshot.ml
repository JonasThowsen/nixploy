open Async
open Core

type 'a section = Observed of 'a | Partial of 'a | Unavailable

type container = {
  id : string;
  name : string;
  state : string;
  managed : bool;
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

type t = {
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

let identifier ?(unit_name = false) text =
  (not (String.is_empty text))
  && String.length text <= 255
  && String.for_all text ~f:(function
    | 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' | '-' | '.' -> true
    | '@' | ':' -> unit_name
    | _ -> false)

let container_id text =
  String.length text = 64
  && String.for_all text ~f:(function
    | '0' .. '9' | 'a' .. 'f' -> true
    | _ -> false)

let json text = Or_error.try_with (fun () -> Yojson.Safe.from_string text)

(* A successful empty listing is evidence. A skipped row, incomplete claim or
   limit is a gap. Multiple sockets for the same protocol and port are normal. *)
let collect ?(allow_duplicates = false) ~limit ~key ~parse rows =
  let seen = Hash_set.create (module String) in
  let rec loop acc partial = function
    | [] -> if partial then Partial (List.rev acc) else Observed (List.rev acc)
    | raw :: rest -> (
        match parse raw with
        | Unavailable -> loop acc true rest
        | (Observed row | Partial row) as result ->
            let id = key row in
            if Hash_set.mem seen id then
              loop acc (partial || not allow_duplicates) rest
            else if Hash_set.length seen = limit then Partial (List.rev acc)
            else (
              Hash_set.add seen id;
              loop (row :: acc)
                (partial || match result with Partial _ -> true | _ -> false)
                rest))
  in
  loop [] false rows

let container line =
  match json line with
  | Ok
      (`List
         [
           `String id;
           `String name;
           `String state;
           `String claim;
           `String key;
           `String project;
           `String target;
         ])
    when container_id id && identifier name && identifier state ->
      let managed = String.equal claim "true" in
      let label value =
        if managed && identifier value then Some value else None
      in
      let resource_key =
        Option.bind (label key) ~f:(fun key ->
            Resource_key.of_observed key
            |> Result.ok
            |> Option.map ~f:Resource_key.to_string)
      in
      let project = label project and target = label target in
      let row = { id; name; state; managed; resource_key; project; target } in
      if
        managed
        && (Option.is_none resource_key
           || Option.is_none project || Option.is_none target)
      then Partial row
      else Observed row
  | _ -> Unavailable

let lines text =
  String.split_lines text |> List.filter ~f:(Fn.non String.is_empty)

let containers text =
  collect ~limit:1024 ~key:(fun row -> row.id) ~parse:container (lines text)

let service = function
  | `Assoc fields -> (
      let field = List.Assoc.find fields ~equal:String.equal in
      match (field "unit", field "active", field "sub") with
      | Some (`String unit_name), Some (`String active), Some (`String sub)
        when identifier ~unit_name:true unit_name
             && String.is_suffix unit_name ~suffix:".service"
             && identifier active && identifier sub ->
          Observed { unit_name; active; sub }
      | _ -> Unavailable)
  | _ -> Unavailable

let services text =
  match json text with
  | Ok (`List rows) ->
      collect ~limit:1024 ~key:(fun row -> row.unit_name) ~parse:service rows
  | _ -> Unavailable

let listener line =
  (* ss -H -lntu: Netid State Recv-Q Send-Q Local Peer. Never retain the address. *)
  match
    String.split_on_chars line ~on:[ ' '; '\t' ]
    |> List.filter ~f:(Fn.non String.is_empty)
  with
  | ("tcp" as net) :: "LISTEN" :: _ :: _ :: local :: _ :: _
  | ("udp" as net) :: "UNCONN" :: _ :: _ :: local :: _ :: _ -> (
      match String.rsplit2 local ~on:':' with
      | Some (address, port)
        when (not (String.is_empty address))
             && String.length port <= 5
             && String.for_all port ~f:Char.is_digit -> (
          match Int.of_string_opt port with
          | Some port when port > 0 && port <= 65535 ->
              Observed
                {
                  protocol = (if String.equal net "tcp" then Tcp else Udp);
                  port;
                }
          | _ -> Unavailable)
      | _ -> Unavailable)
  | _ -> Unavailable

let listeners text =
  let key { protocol; port } =
    (match protocol with Tcp -> "t" | Udp -> "u") ^ Int.to_string port
  in
  collect ~limit:4096 ~allow_duplicates:true ~key ~parse:listener (lines text)

let safe_number n = Int64.(n >= 0L && n <= 9_007_199_254_740_991L)
let valid_total n = safe_number n && Int64.(n > 0L)

let capacity (info : Podman.host_info option) available =
  let cpus =
    Option.bind info ~f:(fun host -> host.cpus)
    |> Option.filter ~f:(fun n -> n > 0 && n <= 1_048_576)
  in
  let memory_total_bytes =
    Option.bind info ~f:(fun host -> host.memory_total_bytes)
    |> Option.filter ~f:valid_total
  in
  let memory_available_bytes =
    Option.filter available ~f:(fun n ->
        safe_number n
        && Option.value_map memory_total_bytes ~default:true ~f:(fun total ->
            Int64.(n <= total)))
  in
  let value = { cpus; memory_total_bytes; memory_available_bytes } in
  match (cpus, memory_total_bytes, memory_available_bytes) with
  | None, None, None -> Unavailable
  | Some _, Some _, Some _ -> Observed value
  | _ -> Partial value

let storage = function
  | Some (usage : Podman.storage_usage)
    when safe_number usage.images_bytes
         && safe_number usage.images_reclaimable_bytes
         && Int64.(usage.images_reclaimable_bytes <= usage.images_bytes)
         && safe_number usage.containers_bytes
         && safe_number usage.volumes_bytes ->
      Observed usage
  | _ -> Unavailable

let read_disk ~target = function
  | Some { Podman.graph_root = Some path; _ }
    when String.is_prefix path ~prefix:"/"
         && String.length path <= 4096
         && String.for_all path ~f:(fun c ->
             Char.to_int c >= 32 && Char.to_int c <> 127) -> (
      let%map.Deferred result = Status.read_disk ~target ~path in
      match result with
      | Ok { total_bytes; available_bytes; _ }
        when valid_total total_bytes
             && safe_number available_bytes
             && Int64.(available_bytes <= total_bytes) ->
          Observed { total_bytes; available_bytes }
      | _ -> Unavailable)
  | _ -> Deferred.return Unavailable

let remote ~target argv parse =
  let%map.Deferred result =
    Remote_command.run ~target ~timeout:(Time_ns.Span.of_sec 30.)
      ~max_output_bytes:1_048_576 argv
  in
  match result with
  | Ok { exit_status = Ok (); stdout; _ } -> parse stdout
  | _ -> Unavailable

let observe ~target ~project ~observed_at_ms connection =
  let open Deferred.Let_syntax in
  let podman query =
    match connection with
    | None -> Deferred.return None
    | Some connection -> query ~connection >>| Result.ok
  in
  let units scope =
    remote ~target
      [
        "systemctl";
        scope;
        "list-units";
        "--all";
        "--type=service";
        "--output=json";
        "--no-pager";
      ]
      services
  in
  let%bind info = podman Podman.read_host_info
  and available = Status.read_mem_available ~target
  and system_services = units "--system"
  and user_services = units "--user" in
  let%map rows = podman Podman.read_snapshot_containers
  and usage = podman Podman.read_snapshot_storage
  and disk = read_disk ~target info
  and listeners = remote ~target [ "ss"; "-H"; "-lntu" ] listeners in
  {
    host = Configuration.Target.host target;
    project;
    target = Configuration.Target.name target;
    observed_at_ms;
    containers = Option.value_map rows ~default:Unavailable ~f:containers;
    system_services;
    user_services;
    listeners;
    host_resources = capacity info available;
    disk;
    storage = storage usage;
  }

let prepare ~working_directory ~target:name ~observed_at_ms =
  let open Deferred.Or_error.Let_syntax in
  let%bind configuration = Nix_configuration.load ~working_directory in
  let%bind () =
    Deferred.return
      (Direct_mode.validate_configuration configuration ~target:name)
  in
  let%bind target =
    Deferred.return (Configuration.find_target configuration name)
  in
  let project = Configuration.project configuration in
  if
    not
      (identifier (Project_name.to_string project)
      && identifier (Target_name.to_string name)
      && String.length (Configuration.Target.host target) <= 255
      && safe_number observed_at_ms)
  then Deferred.Or_error.error_string "invalid snapshot identity"
  else
    let%bind resource_key =
      Deferred.return (Resource_key.derive_current ~project ~target:name)
    in
    let%map connection = Podman.snapshot_connection ~target ~resource_key in
    (project, target, connection)

let load ~working_directory ~target =
  let open Deferred.Let_syntax in
  let observed_at_ms = Caml_unix.gettimeofday () *. 1000. |> Int64.of_float in
  match%bind prepare ~working_directory ~target ~observed_at_ms with
  | Error _ ->
      Deferred.Or_error.error_string
        "host snapshot requires a valid direct target and strict SSH access"
  | Ok (project, target, connection) ->
      let%map snapshot = observe ~target ~project ~observed_at_ms connection in
      if Option.is_some (Process_runner.termination_signal ()) then
        Or_error.error_string "host snapshot interrupted"
      else Ok snapshot

module For_testing = struct
  let containers = containers
  let services = services
  let listeners = listeners
end
