open Async
open Core
module Application = Nixploy.Application
module Deployment_observer = Nixploy_cli_mapping.Deployment_observer
module Inspection_output = Nixploy_cli_mapping.Inspection_output

let fail ?(exit_code = 1) ~json error =
  let message = Error.to_string_hum error in
  eprintf "%s\n%!" message;
  if json then printf "%s%!" (Inspection_output.error_json message);
  Shutdown.exit exit_code

let with_application ~json ~target ~state_db action =
  match Nixploy.Target_name.of_string target with
  | Error error -> fail ~exit_code:2 ~json error
  | Ok target -> (
      let open Deferred.Let_syntax in
      let%bind result =
        let open Deferred.Or_error.Let_syntax in
        let%bind application = Application.open_ ~state_path:state_db () in
        action application target
      in
      match result with
      | Ok () -> Deferred.unit
      | Error error -> fail ~json error)

let with_target ~json ~target action =
  match Nixploy.Target_name.of_string target with
  | Error error -> fail ~exit_code:2 ~json error
  | Ok target -> (
      match%bind action target with
      | Ok () -> Deferred.unit
      | Error error -> fail ~json error)

let common_flags =
  let open Command.Let_syntax in
  let%map_open target =
    flag "--target" (required string) ~aliases:[ "-t" ]
      ~doc:"TARGET target declared by .#nixploy"
  and working_directory =
    flag "--directory"
      (optional_with_default "." string)
      ~aliases:[ "-C" ] ~doc:"DIRECTORY project flake directory"
  and state_db =
    flag "--state-db"
      (optional_with_default (Nixploy.State_path.default ()) string)
      ~doc:"PATH local history and uncertainty database"
  and json =
    flag "--json" no_arg
      ~doc:" emit structured output; diagnostics remain on stderr"
  in
  (target, working_directory, state_db, json)

let status_command =
  Async.Command.async ~summary:"Inspect one target"
    (let%map_open.Command flags = common_flags in
     fun () ->
       let target, working_directory, _state_db, json = flags in
       with_target ~json ~target (fun target ->
           let open Deferred.Or_error.Let_syntax in
           let%bind scope =
             Deferred.return
               (Application.local_scope ~working_directory ~target)
           in
           let%map status = Application.live_status ~scope in
           printf "%s%!"
             ((if json then Inspection_output.status_json
               else Inspection_output.status)
                status)))

let history_command =
  Async.Command.async
    ~summary:"List bounded local deployment history (not remote health)"
    (let%map_open.Command flags = common_flags
     and limit =
       flag "--limit"
         (optional_with_default 25 int)
         ~doc:"COUNT recent operations (1-100)"
     in
     fun () ->
       let target, working_directory, state_db, json = flags in
       with_application ~json ~target ~state_db (fun application target ->
           let open Deferred.Or_error.Let_syntax in
           let%map deployments =
             Application.local_history application ~working_directory ~target
               ~limit
           in
           printf "%s%!"
             ((if json then Inspection_output.history_json
               else Inspection_output.history)
                deployments)))

let logs_command =
  Async.Command.async
    ~summary:"Read a bounded snapshot of the owned running container's logs"
    (let%map_open.Command flags = common_flags
     and since =
       flag "--since" (optional string)
         ~doc:
           "TIME only lines from this RFC 3339 instant on, such as \
            2026-11-01T10:00:00Z"
     in
     fun () ->
       let target, working_directory, _state_db, json = flags in
       let since =
         match since with
         | None -> Ok None
         | Some since ->
             Nixploy.Log_since.of_string since |> Or_error.map ~f:Option.some
       in
       match since with
       | Error error -> fail ~exit_code:2 ~json error
       | Ok since ->
           with_target ~json ~target (fun target ->
               let open Deferred.Or_error.Let_syntax in
               let%map logs =
                 Application.local_logs ?since ~working_directory ~target ()
               in
               if json then printf "%s%!" (Inspection_output.logs_json logs)
               else (
                 eprintf "Container: %s%s\n%!" logs.container_name
                   (if logs.truncated then " (truncated)" else "");
                 List.iter logs.lines ~f:(fun line ->
                     printf "%s%s\n%!"
                       (Option.value_map line.timestamp ~default:""
                          ~f:(fun timestamp -> timestamp ^ " "))
                       line.text))))

let prune_command =
  Async.Command.async
    ~summary:
      "Remove what the live deployment does not use, or all of a stopped target"
    ~readme:(fun () ->
      "By default, removes only what the live deployment does not use: \
       containers the route does not serve, owned secrets no retained \
       container mounts, and owned images beyond those in use and the newest \
       --keep (default 2). The route, the running application and its image \
       are never touched. With --all, removes everything a target owns \
       (containers, fully owned secrets and owned image references) after \
       `nixploy stop` has taken it offline; it refuses while the route exists \
       or a container runs. With --orphan KEY, removes one stopped resource \
       key listed by `nixploy resources` whose target this flake no longer \
       declares. Unlabelled secrets, other images, volumes and data are always \
       retained. Pass --dry-run to preview without changing anything, or --yes \
       to remove.")
    (let%map_open.Command flags = common_flags
     and confirmed =
       flag "--yes" no_arg ~doc:" confirm removal without prompting"
     and dry_run =
       flag "--dry-run" no_arg
         ~doc:" show what would be removed; change nothing"
     and all =
       flag "--all" no_arg
         ~doc:
           " remove everything a stopped target owns (run `nixploy stop` first)"
     and stale =
       flag "--stale" no_arg
         ~doc:" remove only what the live deployment does not use (the default)"
     and keep =
       flag "--keep" (optional int)
         ~doc:
           "COUNT newest owned images to keep besides those in use (default 2)"
     and orphan =
       flag "--orphan" (optional string)
         ~doc:
           "RESOURCE_KEY remove another, undeclared target's resources on this \
            host (see `nixploy resources`)"
     in
     fun () ->
       let target, working_directory, state_db, json = flags in
       let mode :
           ( [ `Orphan of string | `Target of Application.prune_mode ],
             string )
           Result.t =
         match (all, stale, keep, orphan) with
         | _, _, _, Some _ when all || stale || Option.is_some keep ->
             Error "--orphan cannot be combined with --all, --stale or --keep"
         | false, false, None, Some key -> Ok (`Orphan key)
         | true, true, _, _ -> Error "--all and --stale are alternatives"
         | true, _, Some _, _ ->
             Error "--keep applies to the default stale cleanup, not --all"
         | true, false, None, _ -> Ok (`Target Application.Everything)
         | false, _, keep, _ ->
             let keep = Option.value keep ~default:2 in
             if keep < 1 then Error "--keep must be at least 1"
             else Ok (`Target (Application.Stale { keep }))
       in
       match mode with
       | Error message ->
           fail ~exit_code:2 ~json
             (Error.createf "%s; no resources were changed" message)
       | Ok _ when confirmed && dry_run ->
           fail ~exit_code:2 ~json
             (Error.of_string "pass either --yes or --dry-run, not both")
       | Ok _ when not (confirmed || dry_run) ->
           fail ~exit_code:2 ~json
             (Error.of_string
                "NIXPLOY_PRUNE_CONFIRMATION_REQUIRED: pass --yes, or --dry-run \
                 to preview; no resources were changed")
       | Ok (`Orphan resource_key) ->
           if not dry_run then
             Nixploy.Process_runner.handle_termination_signals ();
           with_application ~json ~target ~state_db (fun application target ->
               let open Deferred.Or_error.Let_syntax in
               let%map result =
                 Application.prune_orphan application ~dry_run
                   ~working_directory ~target ~resource_key ~confirmed
               in
               printf "%s%!"
                 ((if json then Inspection_output.orphan_prune_json
                   else Inspection_output.orphan_prune)
                    result))
       | Ok (`Target mode) ->
           if not dry_run then
             Nixploy.Process_runner.handle_termination_signals ();
           with_application ~json ~target ~state_db (fun application target ->
               let open Deferred.Or_error.Let_syntax in
               let%map result =
                 Application.prune_local application ~mode ~dry_run
                   ~working_directory ~target ~confirmed
               in
               if json then printf "%s%!" (Inspection_output.prune_json result)
               else printf "%s%!" (Inspection_output.prune result);
               if Application.prune_secrets_retained result > 0 then
                 eprintf
                   "Warning: retained %d unlabelled legacy secrets; explicit \
                    ownership migration required.\n\
                    %!"
                   (Application.prune_secrets_retained result)))

let stop_command =
  Async.Command.async
    ~summary:"Take a target offline: remove its route and stop its containers"
    ~readme:(fun () ->
      "Removes the target's owned Caddy route first, then sets each owned \
       container's restart policy to no and stops it, so it stays down after a \
       reboot. Nothing is deleted: `nixploy deploy` starts the target again, \
       and `nixploy prune --all --yes` removes a stopped target. With --orphan \
       KEY, stops a resource key listed by `nixploy resources` whose target \
       this flake no longer declares.")
    (let%map_open.Command flags = common_flags
     and orphan =
       flag "--orphan" (optional string)
         ~doc:"RESOURCE_KEY stop another, undeclared target on this host"
     in
     fun () ->
       let target, working_directory, state_db, json = flags in
       Nixploy.Process_runner.handle_termination_signals ();
       with_application ~json ~target ~state_db (fun application target ->
           let open Deferred.Or_error.Let_syntax in
           match orphan with
           | None ->
               let%map result =
                 Application.stop_local application ~working_directory ~target
               in
               printf "%s%!"
                 ((if json then Inspection_output.stop_json
                   else Inspection_output.stop)
                    result)
           | Some resource_key ->
               let%map result =
                 Application.stop_orphan application ~working_directory ~target
                   ~resource_key
               in
               printf "%s%!"
                 ((if json then Inspection_output.orphan_stop_json
                   else Inspection_output.orphan_stop)
                    result)))

let resources_command =
  Async.Command.async
    ~summary:"List every nixploy resource on the target's host"
    ~readme:(fun () ->
      "Groups containers, secrets, images, Caddy routes and mutation markers \
       on the target's host by resource key, and classifies each against this \
       flake: current, declared (another target of this project), orphaned \
       (this project, target no longer declared), other project, or \
       unattributed. Remove orphaned resources with `nixploy prune --orphan \
       KEY`. Read-only; opens no local history.")
    (let%map_open.Command target =
       flag "--target" (required string) ~aliases:[ "-t" ]
         ~doc:"TARGET target declared by .#nixploy whose host is listed"
     and working_directory =
       flag "--directory"
         (optional_with_default "." string)
         ~aliases:[ "-C" ] ~doc:"DIRECTORY project flake directory"
     and json =
       flag "--json" no_arg
         ~doc:" emit structured output; diagnostics remain on stderr"
     and host_snapshot =
       flag "--host-snapshot" no_arg
         ~doc:
           " with --json, report visible Podman containers, systemd services, \
            listening ports, capacity and coverage instead of resource groups"
     in
     fun () ->
       with_target ~json ~target (fun target ->
           let open Deferred.Or_error.Let_syntax in
           if host_snapshot && not json then
             Deferred.Or_error.error_string "--host-snapshot requires --json"
           else if host_snapshot then
             let%bind snapshot =
               Application.host_snapshot ~working_directory ~target
             in
             let%map output =
               Deferred.return (Inspection_output.host_snapshot_json snapshot)
             in
             printf "%s%!" output
           else
             let%map inventory =
               Application.resources ~working_directory ~target
             in
             printf "%s%!"
               ((if json then Inspection_output.resources_json
                 else Inspection_output.resources)
                  inventory)))

let unlock_command =
  Async.Command.async
    ~summary:"Show and remove a retained mutation marker without SSH"
    ~readme:(fun () ->
      "A failed or interrupted deploy, stop, prune or run can leave the \
       target's mutation marker when nixploy cannot be sure what changed. \
       Without --yes, shows the marker, which command held it, and the \
       target's current status, and exits 2. With --yes, removes exactly that \
       marker; it refuses while the recorded holder is still running on this \
       machine. Opens no local history.")
    (let%map_open.Command target =
       flag "--target" (required string) ~aliases:[ "-t" ]
         ~doc:"TARGET target declared by .#nixploy"
     and working_directory =
       flag "--directory"
         (optional_with_default "." string)
         ~aliases:[ "-C" ] ~doc:"DIRECTORY project flake directory"
     and json =
       flag "--json" no_arg
         ~doc:" emit structured output; diagnostics remain on stderr"
     and confirmed =
       flag "--yes" no_arg ~doc:" remove the marker after reviewing the state"
     in
     fun () ->
       with_target ~json ~target (fun target ->
           let open Deferred.Or_error.Let_syntax in
           let%bind result =
             Application.unlock ~working_directory ~target ~confirmed
           in
           printf "%s%!"
             ((if json then Inspection_output.unlock_json
               else Inspection_output.unlock)
                result);
           match result.holder with
           | Some _ when not result.removed ->
               eprintf
                 "NIXPLOY_UNLOCK_CONFIRMATION_REQUIRED: review the state, then \
                  pass --yes; nothing was changed\n\
                  %!";
               Deferred.ok (Shutdown.exit 2)
           | _ -> return ()))

let deploy_dry_run ~target ~working_directory ~json =
  with_target ~json ~target (fun target ->
      let open Deferred.Or_error.Let_syntax in
      eprintf "Dry run: preparing local source snapshot...\n%!";
      let%bind preview =
        Application.dry_run_local_deployment ~working_directory ~target
      in
      printf "%s%!"
        ((if json then Inspection_output.deploy_dry_run_json
          else Inspection_output.deploy_dry_run)
           preview);
      if List.is_empty preview.blockers then return ()
      else (
        (* The result object already describes the blockers. *)
        eprintf "Dry run found %d blocker(s)\n%!" (List.length preview.blockers);
        Deferred.ok (Shutdown.exit 1)))

let deploy_command =
  Async.Command.async
    ~summary:"Deploy one target from a consistent local source snapshot"
    ~readme:(fun () ->
      "With --dry-run, prepares the same snapshot, evaluates the target, \
       builds the image and decrypts secrets locally, then checks SSH, Podman, \
       bind sources, secret ownership, the route and candidate slot, the \
       mutation marker and reboot readiness without changing the remote host, \
       taking the guard or recording history. It exits 1 when it finds a \
       blocker.")
    (let%map_open.Command flags = common_flags
     and dry_run =
       flag "--dry-run" no_arg
         ~doc:" build and check everything, change nothing remotely"
     in
     fun () ->
       let target, working_directory, state_db, json = flags in
       if dry_run then deploy_dry_run ~target ~working_directory ~json
       else (
         Nixploy.Process_runner.handle_termination_signals ();
         with_application ~json ~target ~state_db (fun application target ->
             let open Deferred.Or_error.Let_syntax in
             eprintf "Preparing local source snapshot...\n%!";
             let%bind scope =
               Deferred.return
                 (Application.local_scope ~working_directory ~target)
             in
             let%bind started =
               Application.start_local_deployment application ~working_directory
                 ~target
             in
             let%bind observed =
               Deployment_observer.observe_and_drain application ~scope started
                 ~render_stage:(fun stage message ->
                   eprintf "%s: %s\n%!" stage message)
             in
             match observed with
             | Deployment_observer.Interrupted signal ->
                 eprintf
                   "Deploy interrupted by %s; remote uncertainty evidence may \
                    require reconciliation\n\
                    %!"
                   (Signal.to_string signal);
                 Shutdown.exit 130
             | Completed deployment -> (
                 if json then
                   printf "%s%!" (Inspection_output.deployment_json deployment);
                 match Application.deployment_state deployment with
                 | Succeeded ->
                     if not json then
                       printf "Deployment %s succeeded\n%!"
                         (Application.deployment_id deployment);
                     let%bind.Deferred readiness =
                       Application.host_readiness ~working_directory ~target
                     in
                     (match readiness with
                     | Ok readiness ->
                         List.iter (Nixploy.Host_readiness.warnings readiness)
                           ~f:(fun warning ->
                             eprintf "Warning: reboot readiness %s\n%!" warning)
                     | Error error ->
                         eprintf
                           "Warning: could not check reboot readiness: %s\n%!"
                           (Error.to_string_hum error));
                     Deferred.Or_error.return ()
                 | Requested | Running | Failed | Cancelled ->
                     let error =
                       Error.createf "Deploy failed at %s: %s"
                         (Application.deployment_stage deployment)
                         (Application.deployment_message deployment)
                     in
                     if json then (
                       (* The deployment object on stdout carries the error. *)
                       eprintf "%s\n%!" (Error.to_string_hum error);
                       Deferred.ok (Shutdown.exit 1))
                     else Deferred.Or_error.fail error))))

let command =
  Command.group ~summary:"Daemonless deployment and operations over strict SSH"
    ~readme:(fun () ->
      "Exit codes: 0 success; 1 operation or command-parser error, or blockers \
       found by deploy --dry-run; 2 invalid target or missing prune or unlock \
       confirmation; 130 deployment interrupted after admission. JSON results \
       use stdout; progress and errors use stderr. With --json, a failure also \
       prints {\"error\":{\"code\":...,\"message\":...}} on stdout. History is \
       local evidence, not remote health. Logs are bounded to 500 lines and 64 \
       KiB by the Podman adapter. A mutation whose remote outcome is uncertain \
       keeps the target's mutation marker; review and remove it with `nixploy \
       unlock`.")
    ([
       ("deploy", deploy_command);
       ("status", status_command);
       ("history", history_command);
       ("logs", logs_command);
       ("stop", stop_command);
       ("prune", prune_command);
       ("resources", resources_command);
       ("unlock", unlock_command);
     ]
    @ Nixploy_runbook_cli.Runbook_commands.commands ~list:Application.runbook
        ~run:Application.run)

let () =
  Option.iter (Nixploy.Tool_environment.adopt_ssh_agent ()) ~f:(fun socket ->
      eprintf "Using ssh-agent %s because SSH_AUTH_SOCK was not usable\n%!"
        socket);
  Command_unix.run ~version:"0.1.0-ocaml" command
