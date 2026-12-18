require "test_helper"

class CreditCard::InterestProjectionTest < ActiveSupport::TestCase
  Projection = CreditCard::InterestProjection

  # Cycle: closes on the 1st, due on the 25th. As of Dec 10, the last close is
  # Dec 1, the next is Jan 1 and the statement is due Dec 25. APR 18.25 makes
  # the daily rate exactly 0.0005.
  AS_OF = Date.new(2026, 12, 10)
  DUE = Date.new(2026, 12, 25)

  test "grace active: paying the statement in full on the due date costs nothing and keeps grace" do
    card = card_with_history(grace: true)

    result = Projection.new(card, as_of: AS_OF).project(payment_amount: 1000, payment_date: DUE)

    assert_equal 0, result.projected_interest
    assert_equal :active, result.grace_before
    assert_equal :active, result.grace_after
    assert_equal 1000, result.closed_balance
  end

  test "grace active: paying half charges interest on the daily balance and loses grace" do
    card = card_with_history(grace: true)

    result = Projection.new(card, as_of: AS_OF).project(payment_amount: 500, payment_date: DUE)

    # 23 days at 1000 (Dec 2-24), then 8 days at 500 (Dec 25-Jan 1).
    assert_in_delta 13.5, result.projected_interest, 0.001
    assert_equal :lost, result.grace_after
  end

  test "grace lost: paying in full on the due date still charges trailing interest and restores grace" do
    card = card_with_history(grace: false)

    result = Projection.new(card, as_of: AS_OF).project(payment_amount: 1500, payment_date: DUE)

    assert_equal :lost, result.grace_before
    assert_in_delta 17.25, result.projected_interest, 0.001
    assert_equal :active, result.grace_after
  end

  test "grace lost: paying earlier in the cycle costs less than paying on the due date" do
    card = card_with_history(grace: false)
    projection = Projection.new(card, as_of: AS_OF)

    early = projection.project(payment_amount: 1500, payment_date: Date.new(2026, 12, 12))
    on_due = projection.project(payment_amount: 1500, payment_date: DUE)

    assert_in_delta 7.5, early.projected_interest, 0.001
    assert_operator early.projected_interest, :<, on_due.projected_interest
  end

  test "expected purchases accrue from their posting date when grace is lost" do
    card = card_with_history(grace: false)

    base = Projection.new(card, as_of: AS_OF).project(payment_amount: 1500, payment_date: DUE)
    with_purchases = Projection.new(card, as_of: AS_OF, expected_purchases: 310).project(payment_amount: 1500, payment_date: DUE)

    assert_operator with_purchases.projected_interest, :>, base.projected_interest
    assert with_purchases.assumptions.any?
  end

  test "the minimum payment scenario costs at least as much as paying the statement" do
    card = card_with_history(grace: true)

    minimum, statement, current, custom = Projection.scenarios(card, as_of: AS_OF, payment_amount: 300)

    assert_equal %i[minimum statement current custom], [ minimum, statement, current, custom ].map(&:scenario)
    assert_operator minimum.projected_interest, :>=, statement.projected_interest
    assert_equal 0, statement.projected_interest
    assert_equal minimum.projected_interest - custom.projected_interest, custom.interest_saved_vs_minimum
  end

  test "payoff with a payment that does not cover the monthly interest never pays off" do
    card = card_with_history(grace: true)

    payoff = Projection.new(card, as_of: AS_OF).payoff_at(monthly_payment: 15)

    assert payoff.never_pays_off
    assert_nil payoff.months
  end

  test "payoff at a fixed payment reports months and total interest" do
    card = card_with_history(grace: true)

    payoff = Projection.new(card, as_of: AS_OF).payoff_at(monthly_payment: 500)

    assert_not payoff.never_pays_off
    assert_equal 3, payoff.months
    assert_operator payoff.total_interest, :>, 0
  end

  test "a card without an APR returns no interest and says why, never zero" do
    card = card_with_history(grace: true, apr: nil)

    result = Projection.new(card, as_of: AS_OF).project(payment_amount: 500, payment_date: DUE)

    assert_nil result.projected_interest
    assert result.assumptions.any?
  end

  test "a card without a statement cycle returns no interest and says why" do
    card = card_with_history(grace: true, close_day: nil)

    result = Projection.new(card, as_of: AS_OF).project(payment_amount: 500)

    assert_nil result.projected_interest
    assert result.assumptions.any?
  end

  test "a close day of 31 follows the shorter month" do
    card = card_with_history(grace: true, close_day: 31, due_day: 20)

    result = Projection.new(card, as_of: Date.new(2027, 2, 10)).project(payment_amount: 0, payment_date: Date.new(2027, 2, 20))

    assert_equal Date.new(2027, 2, 28), result.next_close
  end

  test "an intro rate applies until its expiry date, then the step-up rate" do
    card = card_with_history(grace: false)
    card.update!(apr: 0, after_intro_apr: 18.25, intro_apr_expires_on: Date.new(2026, 12, 26))

    result = Projection.new(card, as_of: AS_OF).project(payment_amount: 500, payment_date: DUE)

    # Only Dec 26-Jan 1 accrues: 7 days at 1000 (1500 less 500) x 0.0005.
    assert_in_delta 3.5, result.projected_interest, 0.001
    assert_equal 0, result.apr
  end

  test "the minimum scenario follows a percentage minimum" do
    card = card_with_history(grace: true)
    card.update!(minimum_payment: nil, minimum_payment_percent: 3, minimum_payment_floor: 10)

    assert_equal 30, Projection.new(card, as_of: AS_OF).scenario_amount(:minimum, nil)
  end

  private
    # The statement closed Dec 1 at 1000 (grace) or 1500 (no grace): a prior
    # statement of 500 was paid in full by Nov 25 in the first case only.
    def card_with_history(grace:, apr: 18.25, close_day: 1, due_day: 25, minimum_payment: 100)
      card = CreditCard.create!(statement_close_day: close_day, due_day: due_day, minimum_payment: minimum_payment, apr: apr)
      account = Account.create!(
        family: accounts(:credit_card).family, name: "Projection Card", balance: 0, currency: "USD",
        classification: "liability", status: "active", accountable: card
      )

      entry(account, Date.new(2026, 10, 15), 500)
      entry(account, Date.new(2026, 11, 20), -500) if grace
      entry(account, Date.new(2026, 11, 10), 1000)
      Balance::Materializer.new(account, strategy: :forward).materialize_balances

      card.reload
    end

    def entry(account, date, amount)
      account.entries.create!(name: "Entry", date: date, amount: amount, currency: "USD", entryable: Transaction.new)
    end
end
