defmodule Clay.Application do
  @moduledoc false

  use Application

  @impl Application
  def start(_type, _args) do
    Clay.RuntimeRecovery.reset()

    # Local dev keeps readable logs; everything else ships only approved fields.
    if Application.get_env(:clay, :redact_logs, true),
      do: :ok = Clay.Observability.Redactor.install()

    ClayWeb.BrowserActivity.attach()

    Supervisor.start_link(children(), strategy: :one_for_one, name: Clay.Supervisor)
  end

  @doc false
  def children do
    booted_at = DateTime.utc_now()

    [
      if(Application.get_env(:clay, :local_service, false), do: Clay.ServiceLog),
      Clay.Observability.Reporter,
      ClayWeb.Telemetry,
      Clay.Repo,
      {Phoenix.PubSub, name: Clay.PubSub},
      {Task.Supervisor, name: Clay.TaskSup},
      # What the owner inspected in each open Curve split panel.
      Clay.CutPlan.Inspections,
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
      # Plugins (docs/PLUGINS.md): the catalog, which also sets OPENSCADPATH,
      # and the one run each project may have going.
      Clay.Plugins.Registry,
      {Registry, keys: :unique, name: Clay.Plugins.Running},
      Clay.Local3D,
      Clay.ChatGPT,
      Clay.Agent.Codex.AppServer,
      Clay.Agent.Grok.Catalog,
      {Task, &Clay.Agent.Antigravity.Setup.refresh_at_boot/0},
      Clay.Proposals.Queue,
      # Cleanup precedes proposal resumption and checks, after their dependencies start.
      {Clay.RuntimeRecovery,
       booted_at: booted_at,
       recoveries: Clay.RuntimeRecovery.recoveries(booted_at),
       name: Clay.RuntimeRecovery},
      ClayWeb.Endpoint
    ]
    |> Enum.reject(&is_nil/1)
  end

  @impl Application
  def config_change(changed, _new, removed) do
    ClayWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
