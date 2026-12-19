defmodule Clay.Billing.TrialMail do
  @moduledoc "Trial emails: a waitlisted trial started, or the trial ends soon."
  use Oban.Worker,
    queue: :default,
    max_attempts: 10,
    unique: [period: :infinity, keys: [:trial_id, :kind]]

  import Swoosh.Email
  alias Clay.{Accounts.User, Repo, Usage}
  alias Clay.Billing.{Catalog, Trial}

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"trial_id" => id, "kind" => kind}}) do
    now = DateTime.utc_now()

    with %Trial{state: :active} = trial <- Repo.get(Trial, id),
         :gt <- DateTime.compare(trial.ends_at, now),
         %Usage.Account{plan: :trial} <- Repo.get(Usage.Account, trial.tenant_id),
         %User{} = user <- Repo.get_by(User, tenant_id: trial.tenant_id) do
      email = email(kind, user, trial)
      with {:ok, _} <- Clay.Mailer.deliver(email), do: :ok
    else
      _ -> {:cancel, :trial_not_active}
    end
  end

  defp email("started", user, trial) do
    base(user, "Your Clay trial has started")
    |> text_body("""
    A trial spot opened and your Clay trial has started.

    You have #{Catalog.money(Catalog.cost(trial.terms["credits"]))} of design time for one project until #{date(trial.ends_at)}.
    Your card is saved and hasn't been charged.

    #{url()}
    """)
  end

  defp email("reminder", user, trial) do
    left = Usage.balance(trial.tenant_id)

    base(user, "Your Clay trial ends #{date(trial.ends_at)}")
    |> text_body("""
    Your Clay trial ends #{date(trial.ends_at)}. You have #{Catalog.quantity(left)} left.

    When it ends, your projects become read-only. You keep viewing and downloading them.
    Nothing is charged automatically. Pick a pack or Pro to keep making changes:
    #{url()}
    """)
  end

  defp base(user, subject), do: Clay.Mailer.email(user.email, subject)

  defp date(datetime), do: Calendar.strftime(datetime, "%B %-d")

  defp url, do: ClayWeb.Endpoint.url() <> "/usage"
end
