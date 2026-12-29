open Async
open Core

type image = { reference : string; id : string }
type candidate = { name : string; id : string }
type secret_mount = { source : string; target : string }

type runtime_container = {
  name : string;
  id : string;
  revision : string option;
  operation_id : string option;
  started_at : string option;
}

type command_failure = Known_exit of Error.t | Uncertain_exit of Error.t
type log_line = { timestamp : string option; text : string }
type log_snapshot = { lines : log_line list; truncated : bool }

type runtime_stats = {
  cpu_percent : float option;
  memory_used_bytes : int64;
  memory_limit_bytes : int64 option;
  pids : int option;
}

let podman_timeout = Time_ns.Span.of_min 5.
let build_timeout = Time_ns.Span.of_hr 1.
let max_output = 1_048_576
let image_reference (image : image) = image.reference
let image_id (image : image) = image.id
let candidate_name (candidate : candidate) = candidate.name
let candidate_id (candidate : candidate) = candidate.id
let runtime_container_name container = container.name
let runtime_container_id container = container.id
let runtime_container_revision container = container.revision
let runtime_container_operation_id container = container.operation_id
let runtime_container_started_at container = container.started_at

let label fields name =
  match List.Assoc.find fields ~equal:String.equal name with
  | Some (`String value) when not (String.is_empty value) -> Some value
  | _ -> None

let repository_label labels =
  let identity = Ownership_labels.repository_identity labels in
  match (identity, label labels "io.nixploy.repository") with
  | Some identity, Some alias when not (String.equal identity alias) ->
      Or_error.error_string "container repository labels conflict"
  | _ -> Ok identity

let run ?stdin ?ignore_termination ?(timeout = podman_timeout) args =
  Process_runner.run ?stdin ?ignore_termination
    ~env:(Tool_environment.podman ())
    ~timeout ~max_output_bytes:max_output ~prog:"podman" ~args ()

let run_ok ?stdin ?ignore_termination ?timeout ?(redact = Fn.id) args =
  let open Deferred.Or_error.Let_syntax in
  let%bind result = run ?stdin ?ignore_termination ?timeout args in
  match result.exit_status with
  | Ok () -> Deferred.Or_error.return result
  | Error failure ->
      Deferred.Or_error.errorf "podman failed (%s): %s"
        (Core_unix.Exit_or_signal.to_string_hum (Error failure))
        (String.strip result.stderr |> redact)

let list_connections () =
  let open Deferred.Or_error.Let_syntax in
  let%bind result =
    run_ok [ "system"; "connection"; "list"; "--format"; "json" ]
  in
  Deferred.return (Podman_connection.all_of_json result.stdout)

type remote_ownership = {
  remote_resource_key : string;
  remote_repository : string option;
}

let remote_ownerships_of_containers output ~project ~target =
  let open Or_error.Let_syntax in
  let%bind json =
    Or_error.try_with (fun () -> Yojson.Safe.from_string output)
  in
  match json with
  | `List containers ->
      let%map ownerships =
        List.map containers ~f:(function
          | `Assoc container -> (
              match List.Assoc.find container ~equal:String.equal "Labels" with
              | Some (`Assoc labels) ->
                  let%map remote_repository = repository_label labels in
                  Ownership_labels.resource_key labels ~project ~target
                  |> Option.map ~f:(fun remote_resource_key ->
                      { remote_resource_key; remote_repository })
              | _ -> Ok None)
          | _ -> Ok None)
        |> Or_error.all
      in
      List.filter_opt ownerships
  | _ -> Or_error.error_string "remote Podman list must be a JSON array"

let resource_keys_of_containers output ~project ~target =
  let open Or_error.Let_syntax in
  let%map ownerships =
    remote_ownerships_of_containers output ~project ~target
  in
  List.map ownerships ~f:(fun ownership -> ownership.remote_resource_key)
  |> List.dedup_and_sort ~compare:String.compare

let discover_remote_resource_keys ~project ~target =
  let open Deferred.Or_error.Let_syntax in
  let%bind result =
    Remote_command.run ~target ~timeout:(Time_ns.Span.of_sec 30.)
      ~max_output_bytes:max_output
      [
        "podman";
        "ps";
        "-a";
        "--filter";
        "label=io.nixploy.managed=true";
        "--filter";
        "label=io.nixploy.project=" ^ Project_name.to_string project;
        "--filter";
        "label=io.nixploy.target="
        ^ (Configuration.Target.name target |> Target_name.to_string);
        "--format";
        "json";
      ]
  in
  match result.exit_status with
  | Ok () ->
      Deferred.return
        (remote_ownerships_of_containers result.stdout ~project
           ~target:(Configuration.Target.name target))
  | Error failure ->
      Deferred.Or_error.errorf "remote Podman discovery failed (%s): %s"
        (Core_unix.Exit_or_signal.to_string_hum (Error failure))
        (String.strip result.stderr)

let select_resource_key ~project ~target ~repository_identity ~candidates =
  let open Deferred.Or_error.Let_syntax in
  let candidates =
    List.fold candidates ~init:[] ~f:(fun keys key ->
        if List.mem keys key ~equal:Resource_key.equal then keys
        else key :: keys)
    |> List.rev
  in
  let canonical =
    match candidates with
    | canonical :: _ -> canonical
    | [] -> raise_s [%message "resource key candidates must not be empty"]
  in
  let%bind remote_ownerships = discover_remote_resource_keys ~project ~target in
  let missing_repository =
    List.exists remote_ownerships ~f:(fun ownership ->
        Option.is_none ownership.remote_repository)
  in
  if missing_repository then
    Deferred.Or_error.error_string
      "remote workload lacks repository ownership metadata"
  else
    let requested_ownerships =
      List.filter remote_ownerships ~f:(fun ownership ->
          Option.equal String.equal ownership.remote_repository
            (Some repository_identity))
    in
    let recognize ownership =
      List.find candidates ~f:(fun key ->
          String.equal
            (Resource_key.to_string key)
            ownership.remote_resource_key)
      |> Option.map ~f:(fun key -> (key, ownership))
    in
    let unexpected =
      List.exists requested_ownerships ~f:(fun ownership ->
          Option.is_none (recognize ownership))
    in
    if unexpected then
      Deferred.Or_error.error_string
        "remote workloads owned by this repository use an unexpected resource \
         identity"
    else
      let recognized = List.filter_map requested_ownerships ~f:recognize in
      let recognized_keys =
        List.map recognized ~f:fst
        |> List.dedup_and_sort ~compare:Resource_key.compare
      in
      match recognized_keys with
      | _ :: _ :: _ ->
          Deferred.Or_error.error_string
            "multiple recognized workload identities exist for this repository \
             and target"
      | [ selected ] -> Deferred.Or_error.return selected
      | [] -> (
          let%bind connections = list_connections () in
          let safe_connection_candidates =
            List.filter candidates ~f:(fun key ->
                not
                  (Resource_key.equal key
                     (List.nth candidates 1 |> Option.value ~default:canonical)))
          in
          let matching =
            List.filter safe_connection_candidates ~f:(fun key ->
                Podman_connection.find_by_name connections
                  (Resource_key.to_string key)
                |> Option.is_some)
          in
          match matching with
          | _ :: _ :: _ ->
              Deferred.Or_error.error_string
                "multiple recognized Podman connections exist for this target"
          | [ selected ] -> Deferred.Or_error.return selected
          | [] -> Deferred.Or_error.return canonical)

let verify_ssh target =
  let open Deferred.Or_error.Let_syntax in
  let%bind preflight =
    Remote_command.run ~target ~timeout:(Time_ns.Span.of_sec 30.)
      ~max_output_bytes:65_536 [ "true" ]
  in
  match preflight.exit_status with
  | Ok () -> Deferred.Or_error.return ()
  | Error failure ->
      Deferred.Or_error.errorf "SSH preflight failed (%s): %s"
        (Core_unix.Exit_or_signal.to_string_hum (Error failure))
        (String.strip preflight.stderr)

let remove_connection ~name =
  let%map result = run_ok [ "system"; "connection"; "remove"; name ] in
  Or_error.map result ~f:(fun _ -> ())

let add_connection ~name ~socket =
  let%map result =
    run_ok [ "system"; "connection"; "add"; name; "unix://" ^ socket ]
  in
  Or_error.map result ~f:(fun _ -> ())

let remote_socket_path ~target =
  let open Deferred.Or_error.Let_syntax in
  let%bind result =
    Remote_command.run ~target ~timeout:(Time_ns.Span.of_sec 30.)
      ~max_output_bytes:65_536
      [ "podman"; "info"; "--format"; "{{.Host.RemoteSocket.Path}}" ]
  in
  let path =
    String.strip result.stdout |> String.chop_prefix_if_exists ~prefix:"unix://"
  in
  match result.exit_status with
  | Ok ()
    when String.is_prefix path ~prefix:"/"
         && not (String.exists path ~f:Char.is_whitespace) ->
      return path
  | Ok () ->
      Deferred.Or_error.errorf
        "NIXPLOY_PODMAN_CONNECTION_FAILED: remote Podman reported no usable \
         API socket path (%S)"
        (String.prefix path 256)
  | Error failure ->
      Deferred.Or_error.errorf
        "NIXPLOY_PODMAN_CONNECTION_FAILED: remote `podman info` failed (%s): %s"
        (Core_unix.Exit_or_signal.to_string_hum (Error failure))
        (String.strip result.stderr |> Fn.flip String.prefix 1024)

(* One OpenSSH forward per SSH destination for the life of the process. *)
let forwarded_sockets : (string, string) Hashtbl.t = Hashtbl.create (module String)

let forwarded_socket ~target =
  let open Deferred.Or_error.Let_syntax in
  let key =
    String.concat ~sep:"\000"
      [
        Configuration.Target.user target;
        Configuration.Target.host target;
        Int.to_string (Configuration.Target.port target);
        Remote_command.identity_file target |> Option.value ~default:"";
      ]
  in
  match Hashtbl.find forwarded_sockets key with
  | Some socket -> return socket
  | None ->
      let%bind remote_socket = remote_socket_path ~target in
      let%bind local_socket =
        Deferred.return (Tool_environment.private_socket_path ())
      in
      let%map () =
        Ssh_tunnel.open_unix_forward ~target ~local_socket ~remote_socket
      in
      Hashtbl.set forwarded_sockets ~key ~data:local_socket;
      local_socket

(* Podman's own SSH client ignores ssh_config (HostName, HostKeyAlias) and
   trusts unknown host keys on first use, so Podman never dials SSH itself: it
   talks to a local socket that OpenSSH forwards, under the same strict options
   as every other remote command. *)
let configure_connection ~target ~resource_key =
  let open Deferred.Or_error.Let_syntax in
  let name = Resource_key.to_string resource_key in
  let%bind socket = forwarded_socket ~target in
  let%bind connections = list_connections () in
  let%bind () =
    match Podman_connection.find_by_name connections name with
    | Some connection when Podman_connection.serves_socket connection socket ->
        Deferred.Or_error.return ()
    | Some _ ->
        let%bind () = remove_connection ~name in
        add_connection ~name ~socket
    | None -> add_connection ~name ~socket
  in
  return name

let snapshot_connection ~target ~resource_key =
  let open Deferred.Or_error.Let_syntax in
  let%bind () = verify_ssh target in
  let%map.Deferred connection = configure_connection ~target ~resource_key in
  Ok (Result.ok connection)

let ensure_connection ~target ~resource_key =
  let open Deferred.Or_error.Let_syntax in
  let%bind () = verify_ssh target in
  let%bind name = configure_connection ~target ~resource_key in
  let%bind info = run [ "--connection"; name; "info" ] in
  match info.exit_status with
  | Ok () -> Deferred.Or_error.return name
  | Error failure ->
      Deferred.Or_error.errorf
        "NIXPLOY_PODMAN_CONNECTION_FAILED: SSH works, but Podman connection %s \
         cannot reach the remote Podman service (%s): %s. %s"
        name
        (Core_unix.Exit_or_signal.to_string_hum (Error failure))
        (String.strip info.stderr |> Fn.flip String.prefix 1024)
        (Remote_command.failure_hint target info.stderr)

let preflight_read_only_bind_sources ~target =
  let open Deferred.Or_error.Let_syntax in
  Configuration.Target.run target
  |> Configuration.Run.read_only_binds
  |> Deferred.Or_error.List.iter ~how:`Sequential ~f:(fun bind ->
      let source = Configuration.Read_only_bind.source bind in
      let%bind result =
        Remote_command.run ~target ~timeout:(Time_ns.Span.of_sec 30.)
          ~max_output_bytes:65_536 [ "test"; "-e"; source ]
      in
      match result.exit_status with
      | Ok () -> Deferred.Or_error.return ()
      | Error failure ->
          Deferred.Or_error.errorf
            "read-only bind source %s is missing or inaccessible on the remote \
             host (%s): %s"
            source
            (Core_unix.Exit_or_signal.to_string_hum (Error failure))
            (String.strip result.stderr))

let loaded_reference output =
  let prefixes = [ "Loaded image: "; "Loaded image(s): " ] in
  String.split_lines output
  |> List.find_map ~f:(fun line ->
      let line = String.strip line in
      List.find_map prefixes ~f:(fun prefix ->
          if String.Caseless.is_prefix line ~prefix then
            Some (String.drop_prefix line (String.length prefix) |> String.strip)
          else None))
  |> function
  | Some reference when not (String.is_empty reference) -> Ok reference
  | _ ->
      Or_error.error_string "Podman did not report the loaded image reference"

let image_id_of_inspect output =
  let open Or_error.Let_syntax in
  let%bind json =
    Or_error.try_with (fun () -> Yojson.Safe.from_string output)
  in
  match json with
  | `List [ `Assoc fields ] -> (
      match List.Assoc.find fields ~equal:String.equal "Id" with
      | Some (`String id) when not (String.is_empty id) -> Ok id
      | _ -> Or_error.error_string "loaded image inspect is missing Id")
  | _ ->
      Or_error.error_string
        "loaded image inspect must contain exactly one image"

let load_owned_image ~connection ~resource_key ~revision output_path =
  let open Deferred.Or_error.Let_syntax in
  (* A concurrent deployment of the same archive may remove the archive tag
     between this load and its inspection; loading again restores it. *)
  let rec load remaining =
    let%bind loaded =
      run_ok [ "--connection"; connection; "load"; "-i"; output_path ]
    in
    let%bind reference = Deferred.return (loaded_reference loaded.stdout) in
    let%bind.Deferred inspected =
      run_ok
        [ "--connection"; connection; "inspect"; "--type"; "image"; reference ]
    in
    match inspected with
    | Error _ when remaining > 1 -> load (remaining - 1)
    | Error error -> Deferred.Or_error.fail error
    | Ok inspected ->
        let%map id = Deferred.return (image_id_of_inspect inspected.stdout) in
        (reference, id)
  in
  let%bind archive_reference, id = load 3 in
  let owned =
    Owned_image.reference resource_key ~loaded_at:(Time_float.now ()) ~revision
  in
  let%bind _ = run_ok [ "--connection"; connection; "tag"; id; owned ] in
  let%map () =
    if
      String.equal archive_reference owned
      || String.is_prefix archive_reference ~prefix:"sha256:"
    then Deferred.Or_error.return ()
    else
      (* The archive tag was just written by this load and is never used
         again; removing it lets prune free the image through the owned
         reference alone. A failure only leaves an extra tag behind. *)
      let%map.Deferred _ =
        run [ "--connection"; connection; "untag"; id; archive_reference ]
      in
      Ok ()
  in
  { reference = owned; id }

let build_image ~source ~image_output =
  let open Deferred.Or_error.Let_syntax in
  let%bind build =
    Process_runner.run ~working_directory:(Source.nix_root source)
      ~timeout:build_timeout ~max_output_bytes:max_output ~prog:"nix"
      ~args:
        (Nix_command.build_args ~flake:(Source.nix_flake source)
           ~output:image_output)
      ()
  in
  let%bind output_path =
    match build.exit_status with
    | Error failure ->
        Deferred.Or_error.errorf "Nix image build failed (%s): %s"
          (Core_unix.Exit_or_signal.to_string_hum (Error failure))
          (String.strip build.stderr)
    | Ok () -> (
        match
          String.split_lines build.stdout
          |> List.filter ~f:(Fn.non String.is_empty)
        with
        | [ path ] when String.is_prefix path ~prefix:"/nix/store/" ->
            Deferred.Or_error.return path
        | _ ->
            Deferred.Or_error.error_string
              "Nix build did not return one store path")
  in
  Deferred.Or_error.return output_path

let build_and_load ~connection ~resource_key ~source ~image_output () =
  let open Deferred.Or_error.Let_syntax in
  let%bind output_path = build_image ~source ~image_output in
  load_owned_image ~connection ~resource_key ~revision:(Source.revision source)
    output_path

let labels fields =
  List.concat_map fields ~f:(fun (name, value) ->
      [ "--label"; name ^ "=" ^ value ])

let inspect_container ?ignore_termination ~connection name =
  run_ok ?ignore_termination
    [ "--connection"; connection; "inspect"; "--type"; "container"; name ]

let owned_container output ~project ~target ~resource_key =
  let open Or_error.Let_syntax in
  let%bind json =
    Or_error.try_with (fun () -> Yojson.Safe.from_string output)
  in
  match json with
  | `List [ `Assoc container ] -> (
      match List.Assoc.find container ~equal:String.equal "Config" with
      | Some (`Assoc config) -> (
          match List.Assoc.find config ~equal:String.equal "Labels" with
          | Some (`Assoc labels) ->
              Ok
                (Ownership_labels.exact labels ~project
                   ~target:(Configuration.Target.name target)
                   ~resource_key)
          | _ -> Ok false)
      | _ -> Ok false)
  | _ ->
      Or_error.error_string
        "container inspect must contain exactly one container"

let owned_operation output ~project ~target ~resource_key ~operation_id =
  let open Or_error.Let_syntax in
  let%bind owned = owned_container output ~project ~target ~resource_key in
  if not owned then Ok false
  else
    let%bind json =
      Or_error.try_with (fun () -> Yojson.Safe.from_string output)
    in
    match json with
    | `List [ `Assoc container ] -> (
        match List.Assoc.find container ~equal:String.equal "Config" with
        | Some (`Assoc config) -> (
            match List.Assoc.find config ~equal:String.equal "Labels" with
            | Some (`Assoc labels) ->
                Ok
                  (Option.equal String.equal
                     (label labels "io.nixploy.operation_id")
                     (Some operation_id))
            | _ -> Ok false)
        | _ -> Ok false)
    | _ ->
        Or_error.error_string
          "container inspect must contain exactly one container"

let owned_candidate_collision = owned_container

let repository_owned ?(require_repository_label = false) output
    ~repository_identity =
  let open Or_error.Let_syntax in
  let%bind json =
    Or_error.try_with (fun () -> Yojson.Safe.from_string output)
  in
  match json with
  | `List [ `Assoc container ] -> (
      match List.Assoc.find container ~equal:String.equal "Config" with
      | Some (`Assoc config) -> (
          match List.Assoc.find config ~equal:String.equal "Labels" with
          | Some (`Assoc labels) ->
              let%map canonical_identity = repository_label labels in
              let repository = label labels "io.nixploy.repository" in
              Option.equal String.equal canonical_identity
                (Some repository_identity)
              && ((not require_repository_label)
                 || Option.equal String.equal repository
                      (Some repository_identity))
          | _ -> Ok false)
      | _ -> Ok false)
  | _ ->
      Or_error.error_string
        "container inspect must contain exactly one container"

type placement_state = {
  container : candidate;
  running : bool;
  secret_names : string list option;
  image_id : string option;
}

let secrets_label = "io.nixploy.secrets"

let secret_names_of_labels labels =
  match List.Assoc.find labels ~equal:String.equal secrets_label with
  | Some (`String "") -> Some []
  | Some (`String names) -> Some (String.split names ~on:',')
  | _ -> None

let placement_state_of_container container ~candidate =
  let running =
    match List.Assoc.find container ~equal:String.equal "State" with
    | Some (`Assoc state) -> (
        match List.Assoc.find state ~equal:String.equal "Running" with
        | Some (`Bool running) -> running
        | _ -> false)
    | _ -> false
  in
  let secret_names =
    match List.Assoc.find container ~equal:String.equal "Config" with
    | Some (`Assoc config) -> (
        match List.Assoc.find config ~equal:String.equal "Labels" with
        | Some (`Assoc labels) -> secret_names_of_labels labels
        | _ -> None)
    | _ -> None
  in
  {
    container = candidate;
    running;
    secret_names;
    image_id = label container "Image";
  }

let observe_owned_placement ~connection ~project ~target ~resource_key
    ~repository_identity ~placement =
  let open Deferred.Or_error.Let_syntax in
  let name = Deployment_plan.container_name ~resource_key placement in
  let%bind exists =
    run [ "--connection"; connection; "container"; "exists"; name ]
  in
  match exists.exit_status with
  | Error (`Exit_non_zero 1) -> Deferred.Or_error.return None
  | Error failure ->
      Deferred.Or_error.errorf "could not inspect deployment placement (%s): %s"
        (Core_unix.Exit_or_signal.to_string_hum (Error failure))
        (String.strip exists.stderr)
  | Ok () -> (
      let%bind inspected = inspect_container ~connection name in
      let%bind owned =
        Deferred.return
          (let open Or_error.Let_syntax in
           let%bind target_owned =
             owned_candidate_collision inspected.stdout ~project ~target
               ~resource_key
           in
           let%map repository_owned =
             repository_owned inspected.stdout ~repository_identity
           in
           target_owned && repository_owned)
      in
      if not owned then
        Deferred.Or_error.errorf
          "container %s exists but is not owned by this repository and target"
          name
      else
        let%bind json =
          Deferred.return
            (Or_error.try_with (fun () ->
                 Yojson.Safe.from_string inspected.stdout))
        in
        match json with
        | `List [ `Assoc container ] -> (
            let inspected_name =
              label container "Name"
              |> Option.map ~f:(String.chop_prefix_if_exists ~prefix:"/")
            in
            if not (Option.equal String.equal inspected_name (Some name)) then
              Deferred.Or_error.error_string
                "deployment placement inspect name does not match"
            else
              match List.Assoc.find container ~equal:String.equal "Id" with
              | Some (`String id) when not (String.is_empty id) ->
                  Deferred.Or_error.return
                    (Some
                       (placement_state_of_container container
                          ~candidate:{ name; id }))
              | _ ->
                  Deferred.Or_error.error_string
                    "deployment placement inspect did not contain an ID")
        | _ ->
            Deferred.Or_error.error_string
              "deployment placement inspect must contain exactly one container")

let find_owned_placement ~connection ~project ~target ~resource_key
    ~repository_identity ~placement =
  observe_owned_placement ~connection ~project ~target ~resource_key
    ~repository_identity ~placement
  |> Deferred.Or_error.map ~f:(Option.map ~f:(fun state -> state.container))

let remove_owned_placement ~connection ~project ~target ~resource_key
    ~repository_identity ~placement =
  let open Deferred.Or_error.Let_syntax in
  let%bind candidate =
    find_owned_placement ~connection ~project ~target ~resource_key
      ~repository_identity ~placement
  in
  match candidate with
  | None -> Deferred.Or_error.return ()
  | Some candidate ->
      let%map _ =
        run_ok [ "--connection"; connection; "rm"; "-f"; candidate.id ]
      in
      ()

let prepare_candidate = remove_owned_placement
let max_secret_name_bytes = 253
let max_listed_secrets = 4_096

let valid_secret_name_character = function
  | 'A' .. 'Z' | 'a' .. 'z' | '0' .. '9' | '_' | '.' | '-' -> true
  | _ -> false

let secret_names_of_output output =
  if String.is_empty output then Ok []
  else
    let output =
      if String.is_suffix output ~suffix:"\n" then String.drop_suffix output 1
      else output
    in
    let names = String.split output ~on:'\n' in
    if List.length names > max_listed_secrets then
      Or_error.errorf "Podman secret list exceeds %d entries" max_listed_secrets
    else
      List.mapi names ~f:(fun index name ->
          if String.is_empty name then
            Or_error.errorf
              "Podman secret list contains an empty name at line %d" (index + 1)
          else if String.length name > max_secret_name_bytes then
            Or_error.errorf "Podman secret name at line %d exceeds %d bytes"
              (index + 1) max_secret_name_bytes
          else if not (String.for_all name ~f:valid_secret_name_character) then
            Or_error.errorf
              "Podman secret name at line %d contains an invalid character"
              (index + 1)
          else Ok name)
      |> Or_error.all

let find_owned_slot ~connection ~project ~target ~resource_key
    ~repository_identity ~slot =
  find_owned_placement ~connection ~project ~target ~resource_key
    ~repository_identity
    ~placement:(Deployment_plan.Web_slot { slot; port = 0 })

let secret_args secret_mounts =
  List.concat_map secret_mounts ~f:(fun secret ->
      [
        "--secret";
        sprintf "source=%s,type=env,target=%s" secret.source secret.target;
      ])

type secret_identity = { secret_name : string; secret_id : string }

type prepared_secret_prune = {
  connection : string;
  ownership : (string * string) list;
  eligible : secret_identity list;
  retained : secret_identity list;
}

let secret_ownership ~project ~target ~resource_key ~repository_identity =
  [
    ("io.nixploy.managed", "true");
    ("io.nixploy.project", Project_name.to_string project);
    ( "io.nixploy.target",
      Configuration.Target.name target |> Target_name.to_string );
    ("io.nixploy.resource_key", Resource_key.to_string resource_key);
    ("io.nixploy.repository", repository_identity);
    ("io.nixploy.repository_identity", repository_identity);
  ]

let valid_secret_id id =
  String.length id = 25
  && String.for_all id ~f:(function
    | 'a' .. 'z' | '0' .. '9' -> true
    | _ -> false)

let secret_listing output ~prefix =
  let open Or_error.Let_syntax in
  let lines = String.split_lines output in
  if List.length lines > max_listed_secrets then
    Or_error.error_string "Podman secret listing exceeds entry limit"
  else
    let%bind entries =
      List.map lines ~f:(fun line ->
          match String.split line ~on:'\t' with
          | [ secret_id; secret_name ]
            when valid_secret_id secret_id
                 && String.is_prefix secret_name ~prefix
                 && String.length secret_name > String.length prefix
                 && String.length secret_name <= max_secret_name_bytes
                 && String.for_all secret_name ~f:valid_secret_name_character ->
              Ok { secret_id; secret_name }
          | _ ->
              Or_error.error_string
                "malformed or out-of-scope Podman secret listing")
      |> Or_error.all
    in
    let unique field =
      List.map entries ~f:field
      |> List.contains_dup ~compare:String.compare
      |> not
    in
    if unique (fun s -> s.secret_id) && unique (fun s -> s.secret_name) then
      Ok entries
    else Or_error.error_string "competing Podman secret names or IDs"

let list_resource_secrets ~connection ~resource_key =
  let open Deferred.Or_error.Let_syntax in
  let prefix = Resource_key.to_string resource_key ^ "-" in
  let%bind result =
    run_ok
      [
        "--connection";
        connection;
        "secret";
        "ls";
        "--filter";
        "name=^" ^ prefix;
        "--format";
        "{{.ID}}\t{{.Name}}";
      ]
  in
  Deferred.return (secret_listing result.stdout ~prefix)

let secret_kind ~ownership metadata =
  if
    List.for_all ownership ~f:(fun (key, value) ->
        Option.equal String.equal (label metadata key) (Some value))
  then Ok `Owned
  else if
    List.for_all metadata ~f:(fun (key, _) ->
        not (String.is_prefix key ~prefix:"io.nixploy."))
  then Ok `Legacy
  else
    Or_error.error_string
      "secret has partial, contradictory or foreign ownership"

let inspect_secret_ownership ~connection ~ownership secret =
  let open Deferred.Or_error.Let_syntax in
  let%bind result =
    run_ok
      [
        "--connection";
        connection;
        "secret";
        "inspect";
        "--format";
        {|{"ID":{{json .ID}},"Name":{{json .Spec.Name}},"Labels":{{json .Spec.Labels}}}|};
        secret.secret_id;
      ]
  in
  Deferred.return
    (let open Or_error.Let_syntax in
     let%bind json =
       match
         Or_error.try_with (fun () -> Yojson.Safe.from_string result.stdout)
       with
       | Ok json -> Ok json
       | Error _ -> Or_error.error_string "malformed Podman secret metadata"
     in
     let unique fields =
       not (List.contains_dup (List.map fields ~f:fst) ~compare:String.compare)
     in
     match json with
     | `Assoc fields
       when unique fields
            && Option.equal String.equal (label fields "ID")
                 (Some secret.secret_id)
            && Option.equal String.equal (label fields "Name")
                 (Some secret.secret_name) ->
         let%bind metadata =
           match List.Assoc.find fields ~equal:String.equal "Labels" with
           | Some (`Assoc metadata) when unique metadata -> Ok metadata
           | Some `Null -> Ok []
           | _ -> Or_error.error_string "malformed Podman secret labels"
         in
         secret_kind ~ownership metadata
     | _ ->
         Or_error.error_string
           "Podman secret inspected name or ID does not match")

let preflight_prune_owned_secrets ~connection ~project ~target ~resource_key
    ~repository_identity =
  let open Deferred.Or_error.Let_syntax in
  let ownership =
    secret_ownership ~project ~target ~resource_key ~repository_identity
  in
  let%bind entries = list_resource_secrets ~connection ~resource_key in
  let%map classified =
    Deferred.Or_error.List.map entries ~how:`Sequential ~f:(fun secret ->
        let%map kind = inspect_secret_ownership ~connection ~ownership secret in
        (secret, kind))
  in
  let eligible, retained =
    List.partition_map classified ~f:(function
      | secret, `Owned -> First secret
      | secret, `Legacy -> Second secret)
  in
  { connection; ownership; eligible; retained }

let prepared_secret_prune_counts prepared =
  (List.length prepared.eligible, List.length prepared.retained)

let execute_prepared_secret_prune prepared =
  let open Deferred.Or_error.Let_syntax in
  let%bind () =
    Deferred.Or_error.List.iter (prepared.eligible @ prepared.retained)
      ~how:`Sequential ~f:(fun secret ->
        let%bind kind =
          inspect_secret_ownership ~connection:prepared.connection
            ~ownership:prepared.ownership secret
        in
        let expected_owned =
          List.exists prepared.eligible ~f:(fun s ->
              String.equal s.secret_id secret.secret_id)
        in
        if
          Bool.equal expected_owned
            (match kind with `Owned -> true | `Legacy -> false)
        then Deferred.Or_error.return ()
        else
          Deferred.Or_error.error_string
            "secret ownership changed after preflight")
  in
  let%map () =
    Deferred.Or_error.List.iter prepared.eligible ~how:`Sequential
      ~f:(fun secret ->
        let%map _ =
          run_ok
            [
              "--connection";
              prepared.connection;
              "secret";
              "rm";
              secret.secret_id;
            ]
        in
        ())
  in
  prepared_secret_prune_counts prepared

let secret_replacements ~connection ~ownership ~resource_key ~secrets =
  let open Deferred.Or_error.Let_syntax in
  let%bind existing = list_resource_secrets ~connection ~resource_key in
  Deferred.Or_error.List.map secrets ~how:`Sequential ~f:(fun secret ->
      let name =
        Resource_key.to_string resource_key ^ "-" ^ Secrets.name secret
      in
      let existing =
        List.find existing ~f:(fun s -> String.equal s.secret_name name)
      in
      match existing with
      | None -> Deferred.Or_error.return None
      | Some existing -> (
          let%bind kind =
            inspect_secret_ownership ~connection ~ownership existing
          in
          match kind with
          | `Owned -> Deferred.Or_error.return (Some existing)
          | `Legacy ->
              Deferred.Or_error.errorf
                "refusing to replace unlabelled legacy secret %s; explicit \
                 operator migration required"
                name))

let plan_secret_installation ~connection ~project ~target ~repository_identity
    ~resource_key ~secrets =
  let open Deferred.Or_error.Let_syntax in
  let ownership =
    secret_ownership ~project ~target ~resource_key ~repository_identity
  in
  let%map replacements =
    secret_replacements ~connection ~ownership ~resource_key ~secrets
  in
  List.map2_exn secrets replacements ~f:(fun secret replacement ->
      ( Resource_key.to_string resource_key ^ "-" ^ Secrets.name secret,
        if Option.is_some replacement then `Replace else `Create ))

let install_secrets ~connection ~project ~target ~repository_identity
    ~resource_key ~secrets =
  if List.is_empty secrets then Deferred.Or_error.return []
  else
    let open Deferred.Or_error.Let_syntax in
    let redact = Secrets.redact secrets in
    let ownership =
      secret_ownership ~project ~target ~resource_key ~repository_identity
    in
    let%bind replacements =
      secret_replacements ~connection ~ownership ~resource_key ~secrets
    in
    Deferred.Or_error.List.map (List.zip_exn secrets replacements)
      ~how:`Sequential ~f:(fun (secret, replacement) ->
        let%bind () =
          match replacement with
          | None -> Deferred.Or_error.return ()
          | Some existing ->
              let%map _ =
                run_ok
                  [
                    "--connection";
                    connection;
                    "secret";
                    "rm";
                    existing.secret_id;
                  ]
              in
              ()
        in
        let remote_name =
          Resource_key.to_string resource_key ^ "-" ^ Secrets.name secret
        in
        let%map _ =
          run_ok ~stdin:(Secrets.value secret) ~redact
            ([ "--connection"; connection; "secret"; "create" ]
            @ labels ownership @ [ remote_name; "-" ])
        in
        { source = remote_name; target = Secrets.name secret })

let parse_log_line line =
  match String.lsplit2 line ~on:' ' with
  | Some (timestamp, text)
    when String.mem timestamp 'T' && String.is_suffix timestamp ~suffix:"Z" ->
      { timestamp = Some timestamp; text }
  | _ -> { timestamp = None; text = line }

let redact_log_line line =
  let keys =
    [
      "authorization";
      "database_url";
      "api_key";
      "api-key";
      "password";
      "passwd";
      "token";
      "secret";
      "cookie";
    ]
  in
  let is_space character = Char.is_whitespace character in
  let is_value_end character =
    is_space character || Char.equal character ',' || Char.equal character ';'
  in
  let rec redact line position =
    let lowercase = String.lowercase line in
    let found =
      List.filter_map keys ~f:(fun key ->
          String.substr_index lowercase ~pos:position ~pattern:key
          |> Option.map ~f:(fun index -> (index, key)))
      |> List.min_elt ~compare:(fun (left, _) (right, _) ->
          Int.compare left right)
    in
    match found with
    | None -> line
    | Some (index, key) ->
        let after_key = index + String.length key in
        let rec skip_spaces cursor =
          if cursor < String.length line && is_space line.[cursor] then
            skip_spaces (cursor + 1)
          else cursor
        in
        let after_key =
          if after_key < String.length line && Char.equal line.[after_key] '"'
          then after_key + 1
          else after_key
        in
        let separator = skip_spaces after_key in
        if
          separator >= String.length line
          || not
               (Char.equal line.[separator] ':'
               || Char.equal line.[separator] '=')
        then redact line after_key
        else
          let value_start = skip_spaces (separator + 1) in
          let quoted =
            value_start < String.length line
            && (Char.equal line.[value_start] '"'
               || Char.equal line.[value_start] '\'')
          in
          let secret_start = if quoted then value_start + 1 else value_start in
          let rec value_end cursor =
            if cursor >= String.length line then cursor
            else if quoted && Char.equal line.[cursor] line.[value_start] then
              cursor
            else if
              (not quoted)
              &&
              if String.equal key "authorization" || String.equal key "cookie"
              then Char.equal line.[cursor] ',' || Char.equal line.[cursor] ';'
              else is_value_end line.[cursor]
            then cursor
            else value_end (cursor + 1)
          in
          let value_end = value_end secret_start in
          if Int.equal secret_start value_end then redact line value_end
          else
            let replacement = "[REDACTED]" in
            let line =
              String.prefix line secret_start
              ^ replacement
              ^ String.drop_prefix line value_end
            in
            redact line (secret_start + String.length replacement)
  in
  redact line 0

let bound_logs ?(max_bytes = 65_536) ?(max_lines = 500) output =
  let input = String.rstrip output |> String.split_lines in
  let rec take lines bytes count kept truncated =
    match lines with
    | [] ->
        {
          lines = List.map kept ~f:(Fn.compose parse_log_line redact_log_line);
          truncated;
        }
    | line :: rest ->
        let line_bytes = String.length line + 1 in
        if count >= max_lines || bytes + line_bytes > max_bytes then
          {
            lines = List.map kept ~f:(Fn.compose parse_log_line redact_log_line);
            truncated = true;
          }
        else take rest (bytes + line_bytes) (count + 1) (line :: kept) truncated
  in
  take (List.rev input) 0 0 [] false

let render_log_tail snapshot =
  List.map snapshot.lines ~f:(fun line -> "  | " ^ line.text)
  |> String.concat ~sep:"\n"

let read_only_bind_args run =
  Configuration.Run.read_only_binds run
  |> List.concat_map ~f:(fun bind ->
      [
        "--mount";
        sprintf "type=bind,source=%s,destination=%s,ro=true"
          (Configuration.Read_only_bind.source bind)
          (Configuration.Read_only_bind.destination bind);
      ])

let runtime_args ?(include_ports = true) run ~port ~revision =
  let network =
    Configuration.Run.network run
    |> Option.value_map ~default:[] ~f:(fun network -> [ "--network"; network ])
  in
  let environment =
    Configuration.Run.rendered_environment run ~port ~revision
    |> List.concat_map ~f:(fun (name, value) -> [ "-e"; name ^ "=" ^ value ])
  in
  let ports =
    if include_ports then
      Configuration.Run.ports run
      |> List.concat_map ~f:(fun mapping -> [ "-p"; mapping ])
    else []
  in
  network @ environment @ ports

let pre_start_argvs ~connection ~run:run_config ~port ~revision ~secret_args
    ~image_reference =
  List.map (Configuration.Run.pre_start run_config) ~f:(fun command ->
      [ "--connection"; connection; "run"; "--rm" ]
      @ secret_args
      @ read_only_bind_args run_config
      @ runtime_args ~include_ports:false run_config ~port ~revision
      @ [ image_reference ] @ command)

let runtime_argv ~connection ~name ~run:run_config ~port ~revision ~secret_args
    ~labels:metadata ~image_reference =
  let command =
    Configuration.Run.command run_config |> Option.value ~default:[]
  in
  [ "--connection"; connection; "run"; "-d"; "--name"; name ]
  @ [ "--restart"; "always" ] @ secret_args
  @ read_only_bind_args run_config
  @ runtime_args run_config ~port ~revision
  @ labels metadata @ [ image_reference ] @ command

let run_pre_start ~connection ~target ~placement ~source ~image ~secrets
    ~secret_mounts =
  let run_config = Configuration.Target.run target in
  let port = Deployment_plan.runtime_port placement in
  let redact = Secrets.redact secrets in
  let commands = Configuration.Run.pre_start run_config in
  let argvs =
    pre_start_argvs ~connection ~run:run_config ~port
      ~revision:(Some (Source.revision source))
      ~secret_args:(secret_args secret_mounts)
      ~image_reference:image.reference
  in
  let rec run_all = function
    | [] -> Deferred.return (Ok ())
    | (command, argv) :: rest -> (
        let%bind.Deferred result = run argv in
        match result with
        | Error error -> Deferred.return (Error (Uncertain_exit error))
        | Ok { exit_status = Ok (); _ } -> run_all rest
        | Ok { exit_status = Error failure; stdout; stderr } ->
            let output =
              String.concat ~sep:"\n"
                (List.filter ~f:(Fn.non String.is_empty)
                   [ String.rstrip stdout; String.rstrip stderr ])
            in
            let tail = bound_logs ~max_bytes:16_384 ~max_lines:80 output in
            let error =
              Error.createf
                "pre-start command [%s] failed (%s), last output:\n%s"
                (String.concat ~sep:" " command)
                (Core_unix.Exit_or_signal.to_string_hum (Error failure))
                (match tail.lines with
                | [] -> "  (no output)"
                | _ -> redact (render_log_tail tail))
            in
            let known =
              match failure with
              | `Exit_non_zero code ->
                  not (List.mem [ 125; 255 ] code ~equal:Int.equal)
              | `Signal _ -> false
            in
            Deferred.return
              (Error (if known then Known_exit error else Uncertain_exit error))
        )
  in
  run_all (List.zip_exn commands argvs)

let cleanup_ambiguous_start ~connection ~project ~target ~resource_key
    ~operation_id ~name =
  let rec attempt remaining =
    let open Deferred.Or_error.Let_syntax in
    let%bind exists =
      run ~ignore_termination:true
        [ "--connection"; connection; "container"; "exists"; name ]
    in
    match exists.exit_status with
    | Error (`Exit_non_zero 1) when remaining > 1 ->
        let%bind.Deferred () = Clock_ns.after (Time_ns.Span.of_ms 200.) in
        attempt (remaining - 1)
    | Error (`Exit_non_zero 1) -> Deferred.Or_error.return ()
    | Error failure ->
        Deferred.Or_error.errorf
          "could not inspect ambiguous candidate launch (%s): %s"
          (Core_unix.Exit_or_signal.to_string_hum (Error failure))
          (String.strip exists.stderr)
    | Ok () ->
        let%bind inspected =
          inspect_container ~ignore_termination:true ~connection name
        in
        let%bind owned =
          Deferred.return
            (owned_operation inspected.stdout ~project ~target ~resource_key
               ~operation_id)
        in
        if not owned then
          Deferred.Or_error.errorf
            "ambiguous candidate %s is not owned by this operation" name
        else
          let%bind candidate_id =
            Deferred.return
              (let open Or_error.Let_syntax in
               let%bind json =
                 Or_error.try_with (fun () ->
                     Yojson.Safe.from_string inspected.stdout)
               in
               match json with
               | `List [ `Assoc container ] -> (
                   match List.Assoc.find container ~equal:String.equal "Id" with
                   | Some (`String id) when not (String.is_empty id) -> Ok id
                   | _ ->
                       Or_error.error_string
                         "ambiguous candidate inspect did not contain an ID")
               | _ ->
                   Or_error.error_string
                     "ambiguous candidate inspect must contain one container")
          in
          let%map _ =
            run_ok ~ignore_termination:true
              [ "--connection"; connection; "rm"; "-f"; candidate_id ]
          in
          ()
  in
  attempt 10

let start_candidate ~connection ~project ~target ~resource_key
    ~repository_identity ~placement ~source ~configuration_digest ~operation_id
    ~deployed_at ~image ~secrets ~secret_mounts =
  let name = Deployment_plan.container_name ~resource_key placement in
  let port = Deployment_plan.runtime_port placement in
  let target_name = Configuration.Target.name target |> Target_name.to_string in
  let project_name = Project_name.to_string project in
  let metadata =
    [
      ("io.nixploy.managed", "true");
      ("io.nixploy.project", project_name);
      ("io.nixploy.target", target_name);
      ("io.nixploy.repository", repository_identity);
      ("io.nixploy.repository_identity", repository_identity);
      ("io.nixploy.revision", Source.revision source);
      ("io.nixploy.deployed_at", deployed_at);
      ("io.nixploy.configuration_digest", configuration_digest);
      ("io.nixploy.operation_id", operation_id);
      ("io.nixploy.resource_key", Resource_key.to_string resource_key);
      ( secrets_label,
        List.map secret_mounts ~f:(fun mount -> mount.source)
        |> List.sort ~compare:String.compare
        |> String.concat ~sep:"," );
      ("org.opencontainers.image.source", repository_identity);
      ("org.opencontainers.image.revision", Source.revision source);
    ]
  in
  let run_config = Configuration.Target.run target in
  let argv =
    runtime_argv ~connection ~name ~run:run_config ~port
      ~revision:(Some (Source.revision source))
      ~secret_args:(secret_args secret_mounts)
      ~labels:metadata ~image_reference:image.reference
  in
  let%bind.Deferred started = run_ok ~redact:(Secrets.redact secrets) argv in
  let started =
    Or_error.bind started ~f:(fun started ->
        let id = String.strip started.stdout in
        if String.is_empty id then
          Or_error.error_string "Podman did not return a container ID"
        else Or_error.return { name; id })
  in
  match started with
  | Ok candidate -> Deferred.Or_error.return candidate
  | Error primary -> (
      let%map.Deferred cleanup =
        cleanup_ambiguous_start ~connection ~project ~target ~resource_key
          ~operation_id ~name
      in
      match cleanup with
      | Ok () -> Error primary
      | Error cleanup ->
          Cancellation.mark_cleanup_failed ();
          Error
            (Error.create_s [%message (primary : Error.t) (cleanup : Error.t)]))

let verify_candidate ~connection ~project ~target ~resource_key
    ~repository_identity ~source ~configuration_digest ~operation_id
    ~(image : image) ~(candidate : candidate) =
  let open Deferred.Or_error.Let_syntax in
  let%bind inspected = inspect_container ~connection candidate.name in
  let%bind json =
    Deferred.return
      (Or_error.try_with (fun () -> Yojson.Safe.from_string inspected.stdout))
  in
  match json with
  | `List [ `Assoc container ] ->
      let string_field fields name =
        match List.Assoc.find fields ~equal:String.equal name with
        | Some (`String value) -> Some value
        | _ -> None
      in
      let valid =
        Option.equal String.equal
          (string_field container "Id")
          (Some candidate.id)
        && Option.equal String.equal
             (string_field container "Name")
             (Some candidate.name)
        && Option.equal String.equal
             (string_field container "Image")
             (Some image.id)
        &&
        match List.Assoc.find container ~equal:String.equal "State" with
        | Some (`Assoc state) -> (
            match List.Assoc.find state ~equal:String.equal "Running" with
            | Some (`Bool true) -> true
            | _ -> false)
        | _ -> false
      in
      let%bind owned =
        Deferred.return
          (owned_container inspected.stdout ~project ~target ~resource_key)
      in
      let identity_valid =
        match List.Assoc.find container ~equal:String.equal "Config" with
        | Some (`Assoc config) -> (
            match List.Assoc.find config ~equal:String.equal "Labels" with
            | Some (`Assoc labels) ->
                Option.equal String.equal
                  (label labels "io.nixploy.repository_identity")
                  (Some repository_identity)
                && Option.equal String.equal
                     (label labels "io.nixploy.repository")
                     (Some repository_identity)
                && Option.equal String.equal
                     (label labels "io.nixploy.resource_key")
                     (Some (Resource_key.to_string resource_key))
                && Option.equal String.equal
                     (label labels "io.nixploy.revision")
                     (Some (Source.revision source))
                && Option.equal String.equal
                     (label labels "io.nixploy.configuration_digest")
                     (Some configuration_digest)
                && Option.equal String.equal
                     (label labels "io.nixploy.operation_id")
                     (Some operation_id)
            | _ -> false)
        | _ -> false
      in
      if valid && owned && identity_valid then Deferred.Or_error.return ()
      else
        Deferred.Or_error.error_string
          "candidate container readback did not match"
  | _ ->
      Deferred.Or_error.error_string
        "candidate inspect must contain exactly one container"

let remove_candidate ~connection ~(candidate : candidate) =
  let%bind.Deferred removed =
    run_ok ~ignore_termination:true
      [ "--connection"; connection; "rm"; "-f"; candidate.id ]
  in
  match removed with
  | Ok _ -> Deferred.Or_error.return ()
  | Error removal_error -> (
      let%map.Deferred exists =
        run ~ignore_termination:true
          [ "--connection"; connection; "container"; "exists"; candidate.id ]
      in
      match exists with
      | Ok { exit_status = Error (`Exit_non_zero 1); _ } -> Ok ()
      | _ -> Error removal_error)

let runtime_container_of_inspect output ~project ~target ~resource_key
    ~repository_identity ~expected_name =
  let open Or_error.Let_syntax in
  let%bind owned = owned_container output ~project ~target ~resource_key in
  if not owned then
    Or_error.error_string "active container is not owned by this application"
  else
    let%bind json =
      Or_error.try_with (fun () -> Yojson.Safe.from_string output)
    in
    match json with
    | `List [ `Assoc container ] ->
        let string_field fields name =
          match List.Assoc.find fields ~equal:String.equal name with
          | Some (`String value) when not (String.is_empty value) -> Some value
          | _ -> None
        in
        let name =
          string_field container "Name"
          |> Option.map ~f:(String.chop_prefix_if_exists ~prefix:"/")
        in
        let id = string_field container "Id" in
        let%bind state =
          match List.Assoc.find container ~equal:String.equal "State" with
          | Some (`Assoc state) -> Ok state
          | _ -> Or_error.error_string "active container state is missing"
        in
        let%bind () =
          match List.Assoc.find state ~equal:String.equal "Running" with
          | Some (`Bool true) -> Ok ()
          | _ -> Or_error.error_string "active container is not running"
        in
        let%bind labels =
          match List.Assoc.find container ~equal:String.equal "Config" with
          | Some (`Assoc config) -> (
              match List.Assoc.find config ~equal:String.equal "Labels" with
              | Some (`Assoc labels) -> Ok labels
              | _ -> Or_error.error_string "active container labels are missing"
              )
          | _ -> Or_error.error_string "active container config is missing"
        in
        let revision = label labels "io.nixploy.revision" in
        let operation_id = label labels "io.nixploy.operation_id" in
        let%bind repository = repository_label labels in
        let%bind () =
          if Option.equal String.equal repository (Some repository_identity)
          then Ok ()
          else
            Or_error.error_string
              "active container repository identity does not match"
        in
        let%bind id =
          Option.value_map id
            ~default:(Or_error.error_string "active container ID is missing")
            ~f:Or_error.return
        in
        let%bind name =
          match name with
          | Some name when String.equal name expected_name -> Ok name
          | _ -> Or_error.error_string "active container name does not match"
        in
        if Option.is_none revision || Option.is_none operation_id then
          Or_error.error_string
            "active container immutable identity is incomplete"
        else
          Ok
            {
              name;
              id;
              revision;
              operation_id;
              started_at = string_field state "StartedAt";
            }
    | _ ->
        Or_error.error_string
          "active container inspect must contain one container"

let find_running_placement ~connection ~project ~target ~resource_key
    ~repository_identity ~placement =
  let open Deferred.Or_error.Let_syntax in
  let name = Deployment_plan.container_name ~resource_key placement in
  let%bind inspected = inspect_container ~connection name in
  Deferred.return
    (runtime_container_of_inspect inspected.stdout ~project ~target
       ~resource_key ~repository_identity ~expected_name:name)

let find_running_slot ~connection ~project ~target ~resource_key
    ~repository_identity ~slot =
  find_running_placement ~connection ~project ~target ~resource_key
    ~repository_identity
    ~placement:(Deployment_plan.Web_slot { slot; port = 0 })

let runbook_argv ~connection ~container_id ~command =
  [ "--connection"; connection; "exec" ]
  @ (if Configuration.Runbook_command.interactive command then
       [ "--interactive"; "--tty" ]
     else [])
  @ [ "--"; container_id ]
  @ Configuration.Runbook_command.command command

let exec_runbook ~connection ~container ~command =
  if
    String.length container.id <> 64
    || not
         (String.for_all container.id ~f:(function
           | '0' .. '9' | 'a' .. 'f' -> true
           | _ -> false))
  then
    Deferred.Or_error.error_string
      "runbook requires a full immutable Podman container ID"
  else
    Process_runner.run_streaming
      ~env:(Tool_environment.podman ())
      ~interactive:(Configuration.Runbook_command.interactive command)
      ~prog:"podman"
      ~args:(runbook_argv ~connection ~container_id:container.id ~command)
      ()

(* Podman returns the newest --tail lines, of the --since window when one is
   given. Asking for one line more than is kept lets [bound_logs] keep the
   newest [max_lines] and report longer logs as truncated. *)
let logs_argv ~connection ~max_lines ~since ~container_id =
  let since =
    match since with
    | None -> []
    | Some since -> [ "--since"; Log_since.to_string since ]
  in
  [
    "--connection"; connection; "logs"; "--tail"; Int.to_string (max_lines + 1);
  ]
  @ since
  @ [ "--timestamps"; container_id ]

let read_container_logs ?ignore_termination ?(max_bytes = 65_536)
    ?(max_lines = 500) ?since ~connection container_id =
  let open Deferred.Or_error.Let_syntax in
  let%bind result =
    Process_runner.run ?ignore_termination
      ~env:(Tool_environment.podman ())
      ~timeout:(Time_ns.Span.of_sec 30.) ~max_output_bytes:262_144
      ~prog:"podman"
      ~args:(logs_argv ~connection ~max_lines ~since ~container_id)
      ()
  in
  match result.exit_status with
  | Error failure ->
      Deferred.Or_error.errorf "Podman logs failed (%s): %s"
        (Core_unix.Exit_or_signal.to_string_hum (Error failure))
        (String.strip result.stderr)
  | Ok () ->
      let output =
        if String.is_empty result.stderr then result.stdout
        else result.stdout ^ "\n" ^ result.stderr
      in
      Deferred.Or_error.return (bound_logs ~max_bytes ~max_lines output)

let read_logs ?since ~connection ~container () =
  read_container_logs ?since ~connection container.id

let failed_candidate_state ~connection ~(candidate : candidate) =
  let%map.Deferred.Or_error inspected =
    run_ok ~ignore_termination:true
      [
        "--connection";
        connection;
        "container";
        "inspect";
        "--format";
        "{{.State.Status}} {{.State.ExitCode}} {{.State.Error}}";
        candidate.id;
      ]
  in
  match String.split (String.strip inspected.stdout) ~on:' ' with
  | status :: exit_code :: error ->
      let error = String.concat ~sep:" " error |> String.strip in
      sprintf "state %s, exit code %s%s" status exit_code
        (if String.is_empty error then "" else ", error: " ^ error)
  | _ -> String.strip inspected.stdout

let describe_failed_candidate ~redact ~connection ~(candidate : candidate) =
  let%bind.Deferred state = failed_candidate_state ~connection ~candidate in
  let%map.Deferred logs =
    read_container_logs ~ignore_termination:true ~max_bytes:16_384 ~max_lines:80
      ~connection candidate.id
  in
  let state =
    match state with
    | Ok state -> state
    | Error error -> "state unavailable: " ^ Error.to_string_hum error
  in
  let logs =
    match logs with
    | Ok { lines = []; _ } -> "  (no output)"
    | Ok snapshot ->
        (if snapshot.truncated then "  | ... (earlier output omitted)\n" else "")
        ^ redact (render_log_tail snapshot)
    | Error error -> "  (logs unavailable: " ^ Error.to_string_hum error ^ ")"
  in
  sprintf "Candidate %s (%s), last output:\n%s" candidate.name state logs

let numeric_string fields names =
  List.find_map names ~f:(fun name ->
      match List.Assoc.find fields ~equal:String.Caseless.equal name with
      | Some (`String value) -> Some value
      | Some (`Float value) -> Some (Float.to_string value)
      | Some (`Int value) -> Some (Int.to_string value)
      | _ -> None)

let parse_percent value =
  let value = String.strip value in
  if String.equal value "--" then None
  else
    String.chop_suffix_if_exists value ~suffix:"%"
    |> Float.of_string |> Option.some

let bytes_of_human value =
  let value = String.strip value in
  let index =
    String.findi value ~f:(fun _ character ->
        not (Char.is_digit character || Char.equal character '.'))
    |> Option.value_map ~default:(String.length value) ~f:fst
  in
  let number = String.prefix value index |> Float.of_string in
  let unit =
    String.drop_prefix value index |> String.strip |> String.lowercase
  in
  let multiplier =
    match unit with
    | "" | "b" -> 1.
    | "kb" -> 1_000.
    | "kib" -> 1_024.
    | "mb" -> 1_000_000.
    | "mib" -> 1_048_576.
    | "gb" -> 1_000_000_000.
    | "gib" -> 1_073_741_824.
    | "tb" -> 1_000_000_000_000.
    | "tib" -> 1_099_511_627_776.
    | unit -> failwithf "unsupported memory unit %s" unit ()
  in
  Float.iround_nearest_exn (number *. multiplier) |> Int64.of_int

let stats_of_fields fields =
  let open Or_error.Let_syntax in
  let%bind cpu =
    numeric_string fields [ "cpu_percent"; "CPU"; "CPUPerc"; "cpu" ]
    |> Option.value_map
         ~default:(Or_error.error_string "Podman stats CPU is missing")
         ~f:(fun value -> Or_error.try_with (fun () -> parse_percent value))
  in
  let%bind memory, memory_limit =
    numeric_string fields [ "mem_usage"; "MemUsage"; "memUsage" ]
    |> Option.value_map
         ~default:(Or_error.error_string "Podman stats memory is missing")
         ~f:(fun value ->
           Or_error.try_with (fun () ->
               match String.lsplit2 value ~on:'/' with
               | None -> (bytes_of_human value, None)
               | Some (used, limit) ->
                   (bytes_of_human used, Some (bytes_of_human limit))))
  in
  let pids =
    numeric_string fields [ "pids"; "PIDs"; "PIDS" ]
    |> Option.bind ~f:(fun value -> Int.of_string_opt (String.strip value))
  in
  Ok
    {
      cpu_percent = cpu;
      memory_used_bytes = memory;
      memory_limit_bytes = memory_limit;
      pids;
    }

let parse_stats output =
  let open Or_error.Let_syntax in
  let%bind json =
    Or_error.try_with (fun () -> Yojson.Safe.from_string output)
  in
  match json with
  | `Assoc fields | `List [ `Assoc fields ] -> stats_of_fields fields
  | _ -> Or_error.error_string "Podman stats must contain one object"

let parse_named_stats output =
  let open Or_error.Let_syntax in
  let%bind json =
    Or_error.try_with (fun () -> Yojson.Safe.from_string output)
  in
  match json with
  | `List entries ->
      List.map entries ~f:(function
        | `Assoc fields -> (
            match label fields "name" with
            | None -> Or_error.error_string "Podman stats entry has no name"
            | Some name ->
                let%map stats = stats_of_fields fields in
                (name, stats))
        | _ -> Or_error.error_string "Podman stats entry must be an object")
      |> Or_error.all
  | _ -> Or_error.error_string "Podman stats must be a JSON array"

let read_stats ~connection ~container =
  let open Deferred.Or_error.Let_syntax in
  let%bind result =
    run_ok ~timeout:(Time_ns.Span.of_sec 30.)
      [
        "--connection";
        connection;
        "stats";
        "--no-stream";
        "--format";
        "json";
        container.id;
      ]
  in
  Deferred.return (parse_stats result.stdout)

let restrict_prepared_secret_prune prepared ~remove =
  {
    prepared with
    eligible =
      List.filter prepared.eligible ~f:(fun secret -> remove secret.secret_name);
  }

let prepared_secret_prune_names prepared =
  List.map prepared.eligible ~f:(fun secret -> secret.secret_name)

type owned_image = {
  image_id : string;
  references : string list;
  size_bytes : int64 option;
  containers : int;
}

let owned_images_of_listing output ~repository =
  let open Or_error.Let_syntax in
  let%bind json =
    Or_error.try_with (fun () -> Yojson.Safe.from_string output)
  in
  match json with
  | `Null -> Ok []
  | `List images ->
      let%map parsed =
        List.map images ~f:(function
          | `Assoc fields -> (
              let names =
                match List.Assoc.find fields ~equal:String.equal "Names" with
                | Some (`List names) ->
                    List.filter_map names ~f:(function
                      | `String name -> Some name
                      | _ -> None)
                | _ -> []
              in
              let references =
                List.filter names ~f:(fun name ->
                    Option.is_some (Owned_image.tag ~repository name))
                |> List.dedup_and_sort ~compare:String.compare
              in
              if List.is_empty references then Ok None
              else
                match label fields "Id" with
                | None -> Or_error.error_string "Podman image listing has no Id"
                | Some image_id ->
                    let number name =
                      match List.Assoc.find fields ~equal:String.equal name with
                      | Some (`Int value) -> Some value
                      | _ -> None
                    in
                    Ok
                      (Some
                         {
                           image_id;
                           references;
                           size_bytes =
                             number "Size" |> Option.map ~f:Int64.of_int;
                           containers =
                             number "Containers" |> Option.value ~default:0;
                         }))
          | _ ->
              Or_error.error_string "Podman image listing must contain objects")
        |> Or_error.all
      in
      List.filter_opt parsed
      |> List.dedup_and_sort ~compare:(fun left right ->
          String.compare left.image_id right.image_id)
  | _ -> Or_error.error_string "Podman image listing must be a JSON array"

let list_owned_images ~connection ~resource_key =
  let open Deferred.Or_error.Let_syntax in
  (* Reference filters match repository prefixes and repeat entries, so the
     exact repository is selected here instead. *)
  let%bind result =
    Process_runner.run
      ~env:(Tool_environment.podman ())
      ~timeout:(Time_ns.Span.of_sec 60.) ~max_output_bytes:(4 * max_output)
      ~prog:"podman"
      ~args:[ "--connection"; connection; "images"; "--format"; "json" ]
      ()
  in
  match result.exit_status with
  | Error failure ->
      Deferred.Or_error.errorf "podman images failed (%s): %s"
        (Core_unix.Exit_or_signal.to_string_hum (Error failure))
        (String.strip result.stderr)
  | Ok () ->
      Deferred.return
        (owned_images_of_listing result.stdout
           ~repository:(Owned_image.repository resource_key))

let remove_owned_image_reference ~connection ~resource_key reference =
  match
    Owned_image.tag ~repository:(Owned_image.repository resource_key) reference
  with
  | None ->
      Deferred.Or_error.errorf "refusing to remove non-owned image reference %s"
        reference
  | Some _ ->
      let%map.Deferred.Or_error _ =
        run_ok [ "--connection"; connection; "rmi"; reference ]
      in
      ()

module Labelled = struct
  type t = {
    id : string;
    name : string;
    state : string option;
    status : string option;
    labels : (string * string) list;
  }
end

let string_labels = function
  | Some (`Assoc labels) ->
      List.filter_map labels ~f:(function
        | key, `String value -> Some (key, value)
        | _ -> None)
  | _ -> []

let managed_containers_of_json output =
  let open Or_error.Let_syntax in
  let%bind json =
    Or_error.try_with (fun () -> Yojson.Safe.from_string output)
  in
  match json with
  | `Null -> Ok []
  | `List containers ->
      List.map containers ~f:(function
        | `Assoc fields -> (
            let name =
              match List.Assoc.find fields ~equal:String.equal "Names" with
              | Some (`List (`String name :: _)) -> Some name
              | _ -> label fields "Name"
            in
            match (label fields "Id", name) with
            | Some id, Some name ->
                Ok
                  {
                    Labelled.id;
                    name;
                    state = label fields "State";
                    status = label fields "Status";
                    labels =
                      string_labels
                        (List.Assoc.find fields ~equal:String.equal "Labels");
                  }
            | _ ->
                Or_error.error_string
                  "Podman container listing lacks Id or name")
        | _ ->
            Or_error.error_string
              "Podman container listing must contain objects")
      |> Or_error.all
  | _ -> Or_error.error_string "Podman container listing must be a JSON array"

let list_managed_containers ~connection =
  let open Deferred.Or_error.Let_syntax in
  let%bind result =
    run_ok ~timeout:(Time_ns.Span.of_sec 60.)
      [
        "--connection";
        connection;
        "ps";
        "--all";
        "--filter";
        "label=io.nixploy.managed=true";
        "--format";
        "json";
      ]
  in
  Deferred.return (managed_containers_of_json result.stdout)

let labelled_secrets_of_inspect output =
  let open Or_error.Let_syntax in
  let%bind json =
    Or_error.try_with (fun () -> Yojson.Safe.from_string output)
  in
  match json with
  | `List secrets ->
      List.map secrets ~f:(function
        | `Assoc fields -> (
            let spec =
              match List.Assoc.find fields ~equal:String.equal "Spec" with
              | Some (`Assoc spec) -> spec
              | _ -> []
            in
            match (label fields "ID", label spec "Name") with
            | Some id, Some name ->
                Ok
                  {
                    Labelled.id;
                    name;
                    state = None;
                    status = None;
                    labels =
                      string_labels
                        (List.Assoc.find spec ~equal:String.equal "Labels");
                  }
            | _ ->
                Or_error.error_string "Podman secret inspect lacks ID or name")
        | _ ->
            Or_error.error_string "Podman secret inspect must contain objects")
      |> Or_error.all
  | _ -> Or_error.error_string "Podman secret inspect must be a JSON array"

let list_nixploy_secrets ~connection =
  let open Deferred.Or_error.Let_syntax in
  let%bind listed =
    run_ok
      [
        "--connection";
        connection;
        "secret";
        "ls";
        "--filter";
        "name=^nixploy-";
        "--format";
        "{{.ID}}\t{{.Name}}";
      ]
  in
  let%bind entries =
    Deferred.return (secret_listing listed.stdout ~prefix:"nixploy-")
  in
  let%map inspected =
    Deferred.Or_error.List.concat_map (List.chunks_of entries ~length:100)
      ~how:`Sequential ~f:(fun chunk ->
        let%bind result =
          run_ok ~timeout:(Time_ns.Span.of_sec 30.)
            ([ "--connection"; connection; "secret"; "inspect" ]
            @ List.map chunk ~f:(fun entry -> entry.secret_id))
        in
        Deferred.return (labelled_secrets_of_inspect result.stdout))
  in
  inspected

let nixploy_images_of_listing output =
  let open Or_error.Let_syntax in
  let%bind json =
    Or_error.try_with (fun () -> Yojson.Safe.from_string output)
  in
  match json with
  | `Null -> Ok []
  | `List images ->
      let%map parsed =
        List.map images ~f:(function
          | `Assoc fields -> (
              let references =
                match List.Assoc.find fields ~equal:String.equal "Names" with
                | Some (`List names) ->
                    List.filter_map names ~f:(function
                      | `String name
                        when String.is_prefix name ~prefix:"localhost/nixploy/"
                        ->
                          Some name
                      | _ -> None)
                    |> List.dedup_and_sort ~compare:String.compare
                | _ -> []
              in
              let number name =
                match List.Assoc.find fields ~equal:String.equal name with
                | Some (`Int value) -> Some value
                | _ -> None
              in
              if List.is_empty references then Ok None
              else
                match label fields "Id" with
                | None -> Or_error.error_string "Podman image listing has no Id"
                | Some image_id ->
                    Ok
                      (Some
                         {
                           image_id;
                           references;
                           size_bytes =
                             number "Size" |> Option.map ~f:Int64.of_int;
                           containers =
                             number "Containers" |> Option.value ~default:0;
                         }))
          | _ ->
              Or_error.error_string "Podman image listing must contain objects")
        |> Or_error.all
      in
      List.filter_opt parsed
      |> List.dedup_and_sort ~compare:(fun left right ->
          String.compare left.image_id right.image_id)
  | _ -> Or_error.error_string "Podman image listing must be a JSON array"

let list_nixploy_images ~connection =
  let open Deferred.Or_error.Let_syntax in
  let%bind result =
    Process_runner.run
      ~env:(Tool_environment.podman ())
      ~timeout:(Time_ns.Span.of_sec 60.) ~max_output_bytes:(4 * max_output)
      ~prog:"podman"
      ~args:[ "--connection"; connection; "images"; "--format"; "json" ]
      ()
  in
  match result.exit_status with
  | Error failure ->
      Deferred.Or_error.errorf "podman images failed (%s): %s"
        (Core_unix.Exit_or_signal.to_string_hum (Error failure))
        (String.strip result.stderr)
  | Ok () -> Deferred.return (nixploy_images_of_listing result.stdout)

let stop_container_by_id ~connection ~id =
  let open Deferred.Or_error.Let_syntax in
  (* Disable the restart policy first, so neither podman-restart.service at
     boot nor a racing restart brings a deliberately stopped target back. *)
  let%bind _ =
    run_ok [ "--connection"; connection; "update"; "--restart"; "no"; id ]
  in
  let%map _ = run_ok [ "--connection"; connection; "stop"; id ] in
  ()

let stop_candidate ~connection ~(candidate : candidate) =
  stop_container_by_id ~connection ~id:candidate.id

let verify_container_labels ~connection ~id ~expected =
  let open Deferred.Or_error.Let_syntax in
  let%bind inspected = inspect_container ~connection id in
  let%bind labels =
    Deferred.return
      (let open Or_error.Let_syntax in
       let%bind json =
         Or_error.try_with (fun () -> Yojson.Safe.from_string inspected.stdout)
       in
       match json with
       | `List [ `Assoc container ]
         when Option.equal String.equal (label container "Id") (Some id) -> (
           match List.Assoc.find container ~equal:String.equal "Config" with
           | Some (`Assoc config) ->
               Ok
                 (string_labels
                    (List.Assoc.find config ~equal:String.equal "Labels"))
           | _ -> Or_error.error_string "container inspect has no config")
       | _ ->
           Or_error.error_string "container inspect did not match the listed ID")
  in
  if
    List.for_all expected ~f:(fun (key, value) ->
        Option.equal String.equal
          (List.Assoc.find labels ~equal:String.equal key)
          (Some value))
  then Deferred.Or_error.return ()
  else
    Deferred.Or_error.errorf "container %s ownership changed after listing" id

let stop_labelled_container ~connection ~id ~expected =
  let%bind.Deferred.Or_error () =
    verify_container_labels ~connection ~id ~expected
  in
  stop_container_by_id ~connection ~id

let remove_labelled_container ~connection ~id ~expected =
  let%bind.Deferred.Or_error () =
    verify_container_labels ~connection ~id ~expected
  in
  remove_candidate ~connection ~candidate:{ name = id; id }

let remove_labelled_secret ~connection ~id ~name ~ownership =
  let open Deferred.Or_error.Let_syntax in
  let%bind kind =
    inspect_secret_ownership ~connection ~ownership
      { secret_id = id; secret_name = name }
  in
  match kind with
  | `Legacy ->
      Deferred.Or_error.errorf "secret %s is not fully owned; retained" name
  | `Owned ->
      let%map _ = run_ok [ "--connection"; connection; "secret"; "rm"; id ] in
      ()

let status_timeout = Time_ns.Span.of_sec 30.

let read_query ~connection args =
  run_ok ~timeout:status_timeout ([ "--connection"; connection ] @ args)

let read_snapshot_containers ~connection =
  (* Encode each field as JSON before delimiting rows. In particular a label
     may contain newlines. Never request the labels map or command line. *)
  let format =
    {|[{{json .ID}},{{json .Names}},{{json .State}},{{json (.Label "io.nixploy.managed")}},{{json (.Label "io.nixploy.resource_key")}},{{json (.Label "io.nixploy.project")}},{{json (.Label "io.nixploy.target")}}]|}
  in
  let%map.Deferred.Or_error result =
    read_query ~connection [ "ps"; "--all"; "--no-trunc"; "--format"; format ]
  in
  result.stdout

let read_named_stats ~connection ~names =
  if List.is_empty names then Deferred.Or_error.return []
  else
    let open Deferred.Or_error.Let_syntax in
    let%bind result =
      read_query ~connection
        ([ "stats"; "--no-stream"; "--format"; "json" ] @ names)
    in
    Deferred.return (parse_named_stats result.stdout)

let parse_restart_policies output =
  let open Or_error.Let_syntax in
  let%bind json =
    Or_error.try_with (fun () -> Yojson.Safe.from_string output)
  in
  match json with
  | `List containers ->
      List.map containers ~f:(function
        | `Assoc container -> (
            match
              label container "Name"
              |> Option.map ~f:(String.chop_prefix_if_exists ~prefix:"/")
            with
            | None -> Or_error.error_string "container inspect has no name"
            | Some name ->
                let policy =
                  match
                    List.Assoc.find container ~equal:String.equal "HostConfig"
                  with
                  | Some (`Assoc host_config) -> (
                      match
                        List.Assoc.find host_config ~equal:String.equal
                          "RestartPolicy"
                      with
                      | Some (`Assoc policy) -> label policy "Name"
                      | _ -> None)
                  | _ -> None
                in
                Ok (name, policy))
        | _ -> Or_error.error_string "container inspect entry must be an object")
      |> Or_error.all
  | _ -> Or_error.error_string "container inspect must be a JSON array"

let read_restart_policies ~connection ~names =
  if List.is_empty names then Deferred.Or_error.return []
  else
    let open Deferred.Or_error.Let_syntax in
    let%bind result =
      read_query ~connection ([ "inspect"; "--type"; "container" ] @ names)
    in
    Deferred.return (parse_restart_policies result.stdout)

type storage_usage = {
  images_bytes : int64;
  images_reclaimable_bytes : int64;
  containers_bytes : int64;
  volumes_bytes : int64;
}

let parse_storage_usage ?(require_complete = false) output =
  let open Or_error.Let_syntax in
  let%bind json =
    Or_error.try_with (fun () -> Yojson.Safe.from_string output)
  in
  let%bind rows =
    match json with
    | `List rows ->
        List.map rows ~f:(function
          | `Assoc fields -> (
              let raw name =
                match List.Assoc.find fields ~equal:String.equal name with
                | Some (`Int value) -> Ok (Int64.of_int value)
                | Some (`Intlit value) ->
                    Or_error.try_with (fun () -> Int64.of_string value)
                | _ -> Or_error.errorf "Podman system df is missing %s" name
              in
              match label fields "Type" with
              | None -> Or_error.error_string "Podman system df row has no type"
              | Some kind ->
                  let%bind size = raw "RawSize" in
                  let%map reclaimable = raw "RawReclaimable" in
                  (kind, (size, reclaimable)))
          | _ -> Or_error.error_string "Podman system df row must be an object")
        |> Or_error.all
    | _ -> Or_error.error_string "Podman system df must be a JSON array"
  in
  let%bind () =
    if
      (not require_complete)
      || List.for_all [ "Images"; "Containers"; "Local Volumes" ]
           ~f:(fun kind ->
             List.count rows ~f:(fun (name, _) -> String.equal name kind) = 1)
    then Ok ()
    else
      Or_error.error_string
        "Podman system df returned missing or duplicate rows"
  in
  let find kind =
    List.Assoc.find rows ~equal:String.equal kind
    |> Option.value ~default:(0L, 0L)
  in
  let images_bytes, images_reclaimable_bytes = find "Images" in
  let containers_bytes, _ = find "Containers" in
  let volumes_bytes, _ = find "Local Volumes" in
  Ok { images_bytes; images_reclaimable_bytes; containers_bytes; volumes_bytes }

let query_storage_usage ~require_complete ~connection =
  let open Deferred.Or_error.Let_syntax in
  let%bind result =
    read_query ~connection [ "system"; "df"; "--format"; "json" ]
  in
  Deferred.return (parse_storage_usage ~require_complete result.stdout)

let read_storage_usage = query_storage_usage ~require_complete:false
let read_snapshot_storage = query_storage_usage ~require_complete:true

type host_info = {
  cpus : int option;
  memory_total_bytes : int64 option;
  memory_available_bytes : int64 option;
  graph_root : string option;
}

let parse_host_info output =
  let open Or_error.Let_syntax in
  let%bind json =
    Or_error.try_with (fun () -> Yojson.Safe.from_string output)
  in
  match json with
  | `Assoc info ->
      let section name =
        match List.Assoc.find info ~equal:String.equal name with
        | Some (`Assoc fields) -> fields
        | _ -> []
      in
      let host = section "host" in
      let int64 fields name =
        match List.Assoc.find fields ~equal:String.equal name with
        | Some (`Int value) -> Some (Int64.of_int value)
        | Some (`Intlit value) -> Int64.of_string_opt value
        | _ -> None
      in
      Ok
        {
          cpus = Option.bind (int64 host "cpus") ~f:Int64.to_int;
          memory_total_bytes = int64 host "memTotal";
          (* Podman reports MemFree, which excludes reclaimable page cache;
             status reads MemAvailable from /proc/meminfo instead. *)
          memory_available_bytes = None;
          graph_root = label (section "store") "graphRoot";
        }
  | _ -> Or_error.error_string "Podman info must be a JSON object"

let read_host_info ~connection =
  let open Deferred.Or_error.Let_syntax in
  let%bind result = read_query ~connection [ "info"; "--format"; "json" ] in
  Deferred.return (parse_host_info result.stdout)

module Secret_status = struct
  type t = { name : string; owned : bool }
end

let secret_statuses_of_inspect output ~ownership ~entries =
  let open Or_error.Let_syntax in
  let%bind json =
    Or_error.try_with (fun () -> Yojson.Safe.from_string output)
  in
  match json with
  | `List inspected when List.length inspected = List.length entries ->
      List.map2_exn entries inspected ~f:(fun entry inspected ->
          match inspected with
          | `Assoc fields ->
              let spec =
                match List.Assoc.find fields ~equal:String.equal "Spec" with
                | Some (`Assoc spec) -> spec
                | _ -> []
              in
              let%bind () =
                if
                  Option.equal String.equal (label fields "ID")
                    (Some entry.secret_id)
                  && Option.equal String.equal (label spec "Name")
                       (Some entry.secret_name)
                then Ok ()
                else
                  Or_error.error_string
                    "Podman secret inspected name or ID does not match"
              in
              let%bind metadata =
                match List.Assoc.find spec ~equal:String.equal "Labels" with
                | Some (`Assoc metadata) -> Ok metadata
                | Some `Null | None -> Ok []
                | _ -> Or_error.error_string "malformed Podman secret labels"
              in
              let%map kind = secret_kind ~ownership metadata in
              {
                Secret_status.name = entry.secret_name;
                owned = (match kind with `Owned -> true | `Legacy -> false);
              }
          | _ -> Or_error.error_string "Podman secret inspect must be objects")
      |> Or_error.all
  | _ -> Or_error.error_string "Podman secret inspect did not match the listing"

let read_secret_statuses ~connection ~project ~target ~resource_key
    ~repository_identity =
  let open Deferred.Or_error.Let_syntax in
  let%bind entries = list_resource_secrets ~connection ~resource_key in
  if List.is_empty entries then Deferred.Or_error.return []
  else
    let%bind result =
      read_query ~connection
        ([ "secret"; "inspect" ]
        @ List.map entries ~f:(fun entry -> entry.secret_id))
    in
    Deferred.return
      (secret_statuses_of_inspect result.stdout
         ~ownership:
           (secret_ownership ~project ~target ~resource_key ~repository_identity)
         ~entries)

module For_testing = struct
  let runbook_argv = runbook_argv
  let pre_start_argvs = pre_start_argvs
  let runtime_argv = runtime_argv
  let logs_argv = logs_argv

  let read_container_logs ?since ~connection container_id =
    read_container_logs ?since ~connection container_id

  let loaded_reference = loaded_reference
  let resource_keys_of_containers = resource_keys_of_containers
  let parse_stats = parse_stats
  let parse_named_stats = parse_named_stats
  let parse_restart_policies = parse_restart_policies
  let parse_storage_usage output = parse_storage_usage output
  let parse_host_info = parse_host_info
  let owned_images_of_listing = owned_images_of_listing
  let managed_containers_of_json = managed_containers_of_json
  let labelled_secrets_of_inspect = labelled_secrets_of_inspect
  let nixploy_images_of_listing = nixploy_images_of_listing
  let bound_logs output = bound_logs output
  let secret_names_of_output = secret_names_of_output
  let owned_candidate_collision = owned_candidate_collision
end
