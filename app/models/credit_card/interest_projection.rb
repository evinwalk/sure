# Read-only estimate of the interest a credit card will charge at its next
# statement close, for a chosen payment. Standard average-daily-balance method:
# each day of the open cycle accrues balance x APR / 365, and a statement paid
# in full by its due date under an active grace period accrues nothing.
#
# An estimate, not a statement: fees, balance-transfer APRs and an issuer's own
# rounding are not modelled; an intro APR steps up on its expiry date. Anything guessed or missing is listed in
# `assumptions`, and missing data yields a nil interest, never zero.
class CreditCard::InterestProjection
  SCENARIOS = %i[minimum statement current custom].freeze
  MAX_PAYOFF_MONTHS = 1200

  Result = Data.define(
    :scenario, :currency, :closed_balance, :current_balance, :payment_amount, :payment_date, :due_date,
    :next_close, :apr, :grace_before, :grace_after, :projected_interest, :interest_saved_vs_minimum, :assumptions
  )
  Payoff = Data.define(:months, :total_interest, :never_pays_off, :assumptions)

  # The four standard scenarios side by side; the custom one only when an amount is given.
  def self.scenarios(card, payment_amount: nil, payment_date: nil, **options)
    projection = new(card, **options)
    results = SCENARIOS.filter_map do |scenario|
      amount = projection.scenario_amount(scenario, payment_amount)
      next if scenario == :custom && payment_amount.nil?

      projection.project(payment_amount: amount, payment_date: payment_date, scenario: scenario)
    end

    minimum = results.find { |result| result.scenario == :minimum }&.projected_interest
    results.map do |result|
      saved = minimum && result.projected_interest && minimum - result.projected_interest
      result.with(interest_saved_vs_minimum: saved)
    end
  end

  def initialize(card, as_of: Date.current, expected_purchases: 0, grace: :auto)
    @card = card
    @as_of = as_of
    @expected_purchases = expected_purchases.to_d
    @grace = grace.to_sym
  end

  def project(payment_amount:, payment_date: nil, scenario: :custom)
    assumptions = []
    return unavailable(scenario, payment_amount, payment_date, assumptions) unless ready?(assumptions)

    amount = payment_amount&.to_d
    return unavailable(scenario, payment_amount, payment_date, assumptions << t(:no_payment_amount)) if amount.nil?

    date = (payment_date || due_date).to_date
    clamped = date.clamp((last_close + 1)..next_close)
    assumptions << t(:payment_date_adjusted, date: clamped) if clamped != date
    date = clamped

    grace_before = resolve_grace(assumptions)
    paid_by_due = posted_payments_through(due_date) + (date <= due_date ? amount : 0)
    paid_in_full = closed <= 0 || paid_by_due >= closed
    assumptions << t(:projected_purchases, amount: @expected_purchases.to_s("F")) if @expected_purchases.positive?

    interest = grace_before == :active && paid_in_full ? BigDecimal(0) : accrued_interest(amount, date)

    Result.new(
      scenario: scenario, currency: currency, closed_balance: closed, current_balance: current_balance,
      payment_amount: amount, payment_date: date, due_date: due_date, next_close: next_close, apr: @card.effective_apr(on: @as_of),
      grace_before: grace_before, grace_after: paid_in_full ? :active : :lost,
      projected_interest: interest.round(2), interest_saved_vs_minimum: nil, assumptions: assumptions
    )
  end

  # Months to zero and total interest at a fixed monthly payment, no new purchases.
  def payoff_at(monthly_payment:)
    assumptions = []
    return Payoff.new(nil, nil, false, assumptions) unless ready?(assumptions)

    payment = monthly_payment.to_d
    balance = current_balance
    # The rate the card settles at, past any intro period.
    final_rate = monthly_rate(@as_of.next_year(100))
    return Payoff.new(0, BigDecimal(0), false, assumptions) unless balance.positive?
    return Payoff.new(nil, nil, true, assumptions) if payment <= balance * final_rate

    months = 0
    total_interest = BigDecimal(0)
    while balance.positive? && months < MAX_PAYOFF_MONTHS
      interest = balance * monthly_rate(@as_of >> months)
      total_interest += interest
      balance = balance + interest - payment
      months += 1
    end

    balance.positive? ? Payoff.new(nil, nil, true, assumptions) : Payoff.new(months, total_interest.round(2), false, assumptions)
  end

  def scenario_amount(scenario, custom_amount)
    return custom_amount if scenario == :custom
    return nil unless ready?([])

    case scenario
    when :minimum then minimum_due && [ minimum_due, [ closed - posted_payments_through(@as_of), 0 ].max ].min
    when :statement then [ closed - posted_payments_through(@as_of), 0 ].max
    when :current then [ current_balance, 0 ].max
    end
  end

  private
    def t(key, **options)
      I18n.t("credit_cards.interest_projection.assumptions.#{key}", **options)
    end

    def currency
      @card.account.currency
    end

    # False, with the reasons appended, when there is not enough to estimate.
    def ready?(assumptions)
      assumptions << t(:missing_apr) if [ @as_of, @as_of.next_year(100) ].any? { |date| @card.effective_apr(on: date).blank? }
      assumptions << t(:missing_cycle) unless @card.statement_cycle_configured? && @card.due_day.present?
      return false if assumptions.any?

      assumptions << t(:unknown_balance) if closed.nil?
      assumptions.empty?
    end

    def unavailable(scenario, payment_amount, payment_date, assumptions)
      Result.new(
        scenario: scenario, currency: currency, closed_balance: nil, current_balance: nil, payment_amount: payment_amount,
        payment_date: payment_date, due_date: nil, next_close: nil, apr: @card.effective_apr(on: @as_of), grace_before: nil, grace_after: nil,
        projected_interest: nil, interest_saved_vs_minimum: nil, assumptions: assumptions
      )
    end

    def monthly_rate(date) = @card.effective_apr(on: date).to_d / 100 / 12

    # Upstream's rule: a percentage of the statement, or the stored figure.
    def minimum_due
      return @card.minimum_payment&.to_d unless closed.positive?

      @card.minimum_payment_for(Money.new(closed, currency), as_of: @as_of)&.amount&.to_d
    end

    def last_close = @last_close ||= @card.last_statement_close_date(as_of: @as_of)
    def next_close = @next_close ||= @card.next_statement_close_date(as_of: @as_of)
    def due_date = @due_date ||= @card.payment_due_date_for(last_close)

    def closed
      return @closed if defined?(@closed)

      @closed = balance_on(last_close)
    end

    def current_balance
      @current_balance ||= balance_on(@as_of) || (closed + net_flow_through(@as_of))
    end

    # The same source of truth as CreditCard's statement ledger: the account's
    # balance records, zero when nothing has been posted yet, nil when entries
    # exist that no record covers.
    def balance_on(date)
      return BigDecimal(0) if entries.where(date: ..date).none?

      value = @card.account.balances.where(currency: currency, date: ..date).order(date: :desc).pick(:end_balance)
      value && BigDecimal(value.to_s)
    end

    # Posted, whole and in the card's currency: what the statement ledger counts.
    def entries
      @entries ||= @card.account.entries.excluding_pending.excluding_split_parents.where(currency: currency)
    end

    def flows
      @flows ||= entries.where(entryable_type: "Transaction", date: (last_close + 1)..@as_of)
                        .group(:date).sum(:amount).transform_values { |sum| BigDecimal(sum.to_s) }
    end

    def net_flow_through(date) = flows.sum { |day, amount| day <= date ? amount : 0 }

    def posted_payments_through(date)
      entries.where(entryable_type: "Transaction", date: (last_close + 1)..[ date, @as_of ].min).where("amount < 0").sum(:amount).abs.to_d
    end

    def accrued_interest(payment, payment_date)
      days_left = (next_close - @as_of).to_i
      daily_purchases = @expected_purchases / days_left
      balance = closed

      ((last_close + 1)..next_close).sum(BigDecimal(0)) do |day|
        balance += flows.fetch(day, 0)
        balance += daily_purchases if day > @as_of
        balance -= payment if day == payment_date
        [ balance, 0 ].max * @card.effective_apr(on: day).to_d / 100 / 365
      end
    end

    # :auto reads whether the previous statement was paid in full by its due date.
    def resolve_grace(assumptions)
      return @grace if %i[active lost].include?(@grace)

      previous_close = @card.previous_statement_close_date(as_of: @as_of)
      previous_due = @card.payment_due_date_for(previous_close)
      previous_closed = balance_on(previous_close)
      if previous_closed.nil?
        assumptions << t(:grace_unknown)
        return :lost
      end

      paid = entries.where(entryable_type: "Transaction", date: (previous_close + 1)..previous_due).where("amount < 0").sum(:amount).abs
      status = previous_closed <= 0 || paid >= previous_closed ? :active : :lost
      assumptions << t(:grace_inferred, status: status)
      status
    end
end
