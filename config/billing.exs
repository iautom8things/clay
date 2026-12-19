import Config

config :clay, :billing_units, %{
  "singular" => "credit",
  "plural" => "credits",
  "fit_plural" => "fit credits",
  "cost_usd" => "0.04",
  "fresh_estimate_usd" => "0.70",
  "estimate_threshold" => "25",
  "session_ceiling" => "75",
  "low_balance" => "20"
}

config :clay, :billing_catalog, %{
  "starter" => %{
    "name" => "Starter pack",
    "product_id" => "prod_test_starter",
    "price_id" => "price_test_starter",
    "amount" => 1000,
    "currency" => "usd",
    "mode" => "payment",
    "plan" => "credits",
    "credits" => "100",
    "fit_credits" => "10",
    "months" => 12
  },
  "workshop" => %{
    "name" => "Workshop pack",
    "product_id" => "prod_test_workshop",
    "price_id" => "price_test_workshop",
    "amount" => 2500,
    "currency" => "usd",
    "mode" => "payment",
    "plan" => "credits",
    "credits" => "275",
    "fit_credits" => "27.5",
    "months" => 12
  },
  "pro_monthly" => %{
    "name" => "Pro monthly",
    "product_id" => "prod_test_pro",
    "price_id" => "price_test_pro_monthly",
    "amount" => 6900,
    "currency" => "usd",
    "mode" => "subscription",
    "plan" => "pro",
    "credits" => "750",
    "fit_credits" => "50",
    "months" => 1
  },
  "pro_annual" => %{
    "name" => "Pro annual",
    "product_id" => "prod_test_pro",
    "price_id" => "price_test_pro_annual",
    "amount" => 69000,
    "currency" => "usd",
    "mode" => "subscription",
    "plan" => "pro",
    "credits" => "750",
    "fit_credits" => "50",
    "months" => 12
  },
  "founding_pro" => %{
    "name" => "Founding Pro",
    "product_id" => "prod_test_founding_pro",
    "price_id" => "price_test_founding_pro",
    "amount" => 59000,
    "currency" => "usd",
    "mode" => "subscription",
    "plan" => "pro",
    "credits" => "750",
    "fit_credits" => "50",
    "months" => 12,
    "seat_limit" => 20
  },
  "founding_pack" => %{
    "name" => "Founding pack",
    "product_id" => "prod_test_founding_pack",
    "price_id" => "price_test_founding_pack",
    "amount" => 5000,
    "currency" => "usd",
    "mode" => "payment",
    "plan" => "credits",
    "credits" => "750",
    "fit_credits" => "75",
    "months" => 24,
    "seat_limit" => 50
  }
}

# Fit or it's free: the fit credit a tenant's claims may
# give back each calendar month, by usage plan (nil: no cap beyond the fit grants, which
# for credit packs are 10% of the credits bought), and how many claims in seven days
# raise the FitCreditClaimLimitBreaches alarm. "hosted" shows the claim row in hosted Clay
# and turns Clay.FitClaims.Consumer on; it stays false until a worker emits fit_claim and
# turn_completed and the untrusted worker event checks pass. A hosted turn's end waits up to "late_request_seconds"
# for the gateway to settle the turn's model requests.
config :clay, :fit_claims, %{
  "monthly_credits" => %{"free" => "0", "trial" => "0", "credits" => nil, "pro" => "50"},
  "weekly_alert_after" => 2,
  "late_request_seconds" => 60,
  "hosted" => false
}

config :clay, :stripe,
  base_url: "http://127.0.0.1:12111/v1",
  api_version: "2025-06-30.basil",
  return_url: "http://localhost:4747/billing/return"

# The card-on-file trial. `cap_usd` converts to credits at `cost_usd`; the
# monthly ceiling counts each live trial at its full cap.
config :clay, :billing_trial, %{
  "days" => 14,
  "cap_usd" => "5",
  "reminder_day" => 11,
  "monthly_ceiling_usd" => "150",
  "network_window_days" => 30,
  "device_window_days" => 90,
  "radar_block_score" => 75,
  "verification" => %{
    "name" => "Trial card check",
    "price_id" => "price_test_trial_verification",
    "amount" => 100,
    "currency" => "usd"
  }
}

# How many projects an account can make, by usage plan: a trial's one and the paid plans' ten. Free's is stored but
# never claimed, since hosted Free is read-only and Clay Local has no limit.
# `Clay.Usage.configure_account/4` stores them; hosted `Clay.Projects.create/2`
# claims one before it writes anything.
config :clay, :project_limits, %{free: 3, trial: 1, credits: 10, pro: 10}
