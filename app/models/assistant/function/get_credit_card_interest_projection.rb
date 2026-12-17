class Assistant::Function::GetCreditCardInterestProjection < Assistant::Function
  class << self
    def name
      "get_credit_card_interest_projection"
    end

    def description
      <<~INSTRUCTIONS
        Estimate the interest a credit card will charge at its next statement close under
        different payments: the minimum payment, the statement balance, the current balance,
        and an optional custom payment_amount, side by side. Each scenario reports the interest
        and whether the interest-free grace period would be active afterwards.

        - Always say these are estimates, not what the issuer will charge, and mention every
          entry in assumptions (missing APR or statement dates, expected purchases, whether the
          grace period was inferred).
        - A nil projected_interest means it could not be estimated; say why from assumptions and
          never present it as zero.
        - monthly_payment adds a payoff estimate: months to zero and total interest at that fixed
          payment with no new purchases, or never_pays_off when it does not cover the interest.
        - payment_date defaults to the statement due date.

        account_id must be the exact id returned by get_accounts. Credit card accounts only.
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(
      required: [ "account_id" ],
      properties: {
        account_id: { type: "string", description: "The credit card account's id, exactly as returned by get_accounts." },
        payment_amount: { type: "number", minimum: 0, description: "A custom payment to compare against the standard scenarios." },
        payment_date: { type: "string", description: "ISO date (YYYY-MM-DD) the payment is made. Defaults to the due date." },
        expected_purchases: { type: "number", minimum: 0, description: "New purchases still expected this statement cycle (default 0)." },
        monthly_payment: { type: "number", minimum: 0, description: "A fixed monthly payment, for the payoff estimate." }
      }
    )
  end

  def call(params = {})
    return { error: "account_id is not a valid id", hint: "Pass the exact id returned by get_accounts." } unless valid_uuid?(params["account_id"])

    account = user.accessible_accounts.visible.find(params["account_id"])
    unless account.accountable_type == "CreditCard"
      return { error: "Interest projections cover credit card accounts only", hint: "Do not retry with this account." }
    end

    payment_date = Date.iso8601(params["payment_date"].to_s) if params["payment_date"].present?
    options = { as_of: Date.current, expected_purchases: params["expected_purchases"].to_d }
    scenarios = CreditCard::InterestProjection.scenarios(
      account.credit_card, payment_amount: params["payment_amount"]&.to_d, payment_date: payment_date, **options
    )
    payoff = CreditCard::InterestProjection.new(account.credit_card, **options).payoff_at(monthly_payment: params["monthly_payment"]) if params["monthly_payment"]

    serialize(account, scenarios, payoff)
  rescue Date::Error
    { error: "payment_date must be an ISO date (YYYY-MM-DD)" }
  end

  private
    def serialize(account, scenarios, payoff)
      reference = scenarios.first
      {
        account_currency: account.currency,
        apr: reference.apr&.to_f,
        closed_balance: money(reference.closed_balance, account),
        current_balance: money(reference.current_balance, account),
        due_date: reference.due_date&.iso8601,
        next_close: reference.next_close&.iso8601,
        grace_before: reference.grace_before,
        scenarios: scenarios.map { |scenario| serialize_scenario(scenario, account) },
        payoff: payoff && {
          months: payoff.months, total_interest: money(payoff.total_interest, account), never_pays_off: payoff.never_pays_off
        },
        assumptions: (scenarios.flat_map(&:assumptions) + Array(payoff&.assumptions)).uniq,
        note: "These are estimates, not what the issuer will charge. State the assumptions."
      }.compact
    end

    def serialize_scenario(scenario, account)
      {
        scenario: scenario.scenario.to_s,
        payment_amount: money(scenario.payment_amount, account),
        payment_date: scenario.payment_date&.iso8601,
        projected_interest: money(scenario.projected_interest, account),
        interest_saved_vs_minimum: money(scenario.interest_saved_vs_minimum, account),
        grace_after: scenario.grace_after
      }.compact
    end

    def money(amount, account)
      amount && Money.new(amount, account.currency).format
    end
end
