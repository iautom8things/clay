defmodule Clay.Application do
  @moduledoc false

  use Application
  require Logger

  @impl Application
  def start(_type, _args) do
    Clay.RuntimeRecovery.reset()

    # Local dev keeps readable logs; everything else ships only approved fields.
    if Application.get_env(:clay, :redact_logs, true),
      do: :ok = Clay.Observability.Redactor.install()

    if not Clay.Hosted.enabled?(), do: ClayWeb.BrowserActivity.attach()

    Supervisor.start_link(children(Clay.Hosted.role()), supervisor_options())
  end

  # The worker's turn driver is significant: when it exits, so does the BEAM.
  @doc false
  def supervisor_options,
    do: [strategy: :one_for_one, name: Clay.Supervisor, auto_shutdown: :any_significant]

  def children(:control) do
    booted_at = DateTime.utc_now()

    [
      if(Application.get_env(:clay, :local_service, false), do: Clay.ServiceLog),
      Clay.Observability.Reporter,
      ClayWeb.Telemetry,
      Clay.Repo,
      # On AWS, control signs with the instance role's keys, fetched before anything
      # uses them, and ECS with the launch role it assumes with them.
      if(opts = Application.get_env(:clay, Clay.AWS.InstanceRole),
        do: {Clay.AWS.InstanceRole, opts}
      ),
      if(opts = Application.get_env(:clay, Clay.AWS.AssumedRole),
        do: {Clay.AWS.AssumedRole, opts}
      ),
      Clay.RateLimiter,
      {DNSCluster, query: Application.get_env(:clay, :dns_cluster_query) || :ignore},
      {Phoenix.PubSub, name: Clay.PubSub},
      {Clay.Runner.Notifications, repo: Clay.Repo, channel: "worker_events"},
      # A gateway stop or its release wakes the project's chat (Clay.Screening.gateway_stops/1).
      {Clay.Runner.Notifications,
       repo: Clay.Repo,
       channel: "gateway_screening",
       topic: "project:",
       name: :gateway_screening_wakeups},
      {Task.Supervisor, name: Clay.TaskSup},
      # What the owner inspected in each open Curve split panel, Local only.
      if(not Clay.Hosted.enabled?(), do: Clay.CutPlan.Inspections),
      Clay.Downloads.Preparation,
      {Task.Supervisor, name: Clay.ThumbSup},
      Clay.Thumbnails,
      {Registry, keys: :unique, name: Clay.AgentRegistry},
      {DynamicSupervisor, name: Clay.AgentSup, strategy: :one_for_one},
      {DynamicSupervisor, name: Clay.NarratorSup, strategy: :one_for_one},
      Clay.Studio.ReelWriter,
      Clay.Studio.Cues,
      Clay.Jobs,
      Clay.Export.PrintJob,
      {Oban, Application.fetch_env!(:clay, Oban)},
      # Hosted fit claims open and settle from worker events (Clay.FitClaims.Hosted)
      # once "hosted" is on in the fit-claims config; until then the consumer is off.
      if(Clay.Hosted.enabled?(), do: Clay.FitClaims.Consumer),
      # A hosted turn's checkpoint is staged and promoted from worker events,
      # and its replies folded into the chat.
      if(Clay.Hosted.enabled?(), do: Clay.Runner.Promotion),
      if(Clay.Hosted.enabled?(), do: Clay.Runner.Replies),
      # Plugins (docs/PLUGINS.md): the catalog, which also sets OPENSCADPATH,
      # and the one run each project may have going.
      Clay.Plugins.Registry,
      {Registry, keys: :unique, name: Clay.Plugins.Running},
      Clay.Local3D,
      Clay.ChatGPT,
      Clay.Agent.Codex.AppServer,
      Clay.Agent.Grok.Catalog,
      {Task, &Clay.Agent.Antigravity.Setup.refresh_at_boot/0},
      ClayWeb.OpenPages,
      ClayWeb.PageLoads,
      if(not Clay.Hosted.enabled?(), do: Clay.Proposals.Queue),
      # Cleanup precedes proposal resumption and checks, after their dependencies start.
      {Clay.RuntimeRecovery,
       booted_at: booted_at,
       recoveries: Clay.RuntimeRecovery.recoveries(booted_at),
       name: Clay.RuntimeRecovery},
      ClayWeb.Endpoint,
      ClayWeb.DownloadEndpoint
    ]
    |> Enum.reject(&is_nil/1)
  end

  def children(:gateway) do
    [
      Clay.Observability.Reporter,
      ClayWeb.Telemetry,
      Clay.Gateway.Repo,
      Clay.Gateway.Limits,
      Clay.Gateway.BootstrapAdmission,
      Clay.Gateway.TPMBudget,
      {Task.Supervisor, name: Clay.Gateway.StreamSupervisor},
      Clay.Gateway.Streams,
      {Clay.Gateway.Drain, name: Clay.Gateway.Drain},
      {Phoenix.PubSub, name: Clay.PubSub},
      {Clay.Runner.Notifications, repo: Clay.Gateway.Repo, channel: "worker_commands"},
      ClayGateway.Endpoint
    ]
  end

  def children(:worker) do
    [
      Clay.Observability.Reporter,
      Clay.Runner.Worker,
      {Phoenix.PubSub, name: Clay.PubSub},
      {Task.Supervisor, name: Clay.TaskSup},
      {Task.Supervisor, name: Clay.ThumbSup},
      Clay.Thumbnails,
      {Registry, keys: :unique, name: Clay.AgentRegistry},
      {DynamicSupervisor, name: Clay.AgentSup, strategy: :one_for_one},
      {DynamicSupervisor, name: Clay.NarratorSup, strategy: :one_for_one},
      Clay.Plugins.Registry,
      {Registry, keys: :unique, name: Clay.Plugins.Running},
      {DynamicSupervisor, name: Clay.Runner.Supervisor, strategy: :one_for_one},
      if(driver = Application.get_env(:clay, Clay.Runner.Driver),
        do: Supervisor.child_spec({Clay.Runner.Driver, driver}, significant: true)
      )
    ]
    |> Enum.reject(&is_nil/1)
  end

  @impl Application
  def prep_stop(state) do
    if Clay.Hosted.role() == :gateway do
      case Clay.Gateway.Streams.drain_all() do
        :ok -> :ok
        _error -> Logger.error("Gateway stopped without successful drain")
      end
    end

    state
  end

  @impl Application
  def config_change(changed, _new, removed) do
    case Clay.Hosted.role() do
      :control ->
        ClayWeb.Endpoint.config_change(changed, removed)
        ClayWeb.DownloadEndpoint.config_change(changed, removed)

      :gateway ->
        ClayGateway.Endpoint.config_change(changed, removed)

      :worker ->
        :ok
    end

    :ok
  end
end
