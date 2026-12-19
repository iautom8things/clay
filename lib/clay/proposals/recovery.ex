defmodule Clay.Proposals.Recovery do
  @moduledoc false

  def steps(booted_at) do
    if not Clay.Hosted.enabled?() and Application.get_env(:clay, :proposal_recovery, true) do
      [
        {Clay.Proposals, :recover_picks, []},
        {Clay.Proposals, :recover, [booted_at]}
      ]
    else
      []
    end
  end
end
