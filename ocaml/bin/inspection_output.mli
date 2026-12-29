val status : Nixploy.Application.status -> string
val history : Nixploy.Application.deployment list -> string
val status_json : Nixploy.Application.status -> string
val history_json : Nixploy.Application.deployment list -> string
val deployment_json : Nixploy.Application.deployment -> string
val logs_json : Nixploy.Application.log_snapshot -> string
val prune : Nixploy.Application.prune_result -> string
val prune_json : Nixploy.Application.prune_result -> string
val resources : Nixploy.Inventory.t -> string
val resources_json : Nixploy.Inventory.t -> string
val host_snapshot_json : Nixploy.Host_snapshot.t -> string Core.Or_error.t
val orphan_prune : Nixploy.Orphan_prune.t -> string
val orphan_prune_json : Nixploy.Orphan_prune.t -> string
val stop : Nixploy.Stop.t -> string
val stop_json : Nixploy.Stop.t -> string
val orphan_stop : Nixploy.Orphan_prune.stopped -> string
val orphan_stop_json : Nixploy.Orphan_prune.stopped -> string
val deploy_dry_run : Nixploy.Deployment.dry_run -> string
val deploy_dry_run_json : Nixploy.Deployment.dry_run -> string
val unlock : Nixploy.Application.unlock -> string
val unlock_json : Nixploy.Application.unlock -> string

val error_code : string -> string option
(** The first [NIXPLOY_*] code written as [NIXPLOY_CODE:] in a diagnostic;
    environment variable names mentioned in hints are not codes. *)

val error_json : string -> string
(** [{"error":{"code":...,"message":...}}] for a failed command run with
    [--json]; the same diagnostic also goes to stderr. *)
