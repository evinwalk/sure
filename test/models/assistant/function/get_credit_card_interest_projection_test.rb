require "test_helper"

class Assistant::Function::GetCreditCardInterestProjectionTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    @account = accounts(:credit_card)
    @account.credit_card.update!(statement_close_day: 1, due_day: 25, apr: 18.25, minimum_payment: 100)
  end

  test "is hidden without preview features and listed with them" do
    assert_not_includes Assistant.function_classes(@user), Assistant::Function::GetCreditCardInterestProjection

    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))

    assert_includes Assistant.function_classes(@user), Assistant::Function::GetCreditCardInterestProjection
  end

  test "returns every scenario plus the custom one, with grace and dates" do
    result = call_tool("account_id" => @account.id, "payment_amount" => 250)

    assert_equal %w[minimum statement current custom], result[:scenarios].map { |scenario| scenario[:scenario] }
    assert_equal "USD", result[:account_currency]
    assert result[:due_date].present?
    assert result[:next_close].present?
    assert result[:grace_before].present?
    assert result[:scenarios].all? { |scenario| scenario.key?(:grace_after) }
    assert_includes result[:note], "estimate"
  end

  test "adds a payoff estimate when a monthly payment is given" do
    result = call_tool("account_id" => @account.id, "monthly_payment" => 500)

    assert result.key?(:payoff)
    assert_not_includes result[:scenarios].map { |scenario| scenario[:scenario] }, "custom"
  end

  test "reports missing data as assumptions instead of a zero" do
    @account.credit_card.update!(apr: nil)

    result = call_tool("account_id" => @account.id)

    assert result[:scenarios].all? { |scenario| scenario[:projected_interest].nil? }
    assert result[:assumptions].any?
  end

  test "refuses an account that is not a credit card" do
    result = call_tool("account_id" => accounts(:depository).id)

    assert_match(/credit card/i, result[:error])
  end

  test "refuses a malformed account id and a bad date" do
    assert_equal "account_id is not a valid id", call_tool("account_id" => "nope")[:error]
    assert_match(/payment_date/, call_tool("account_id" => @account.id, "payment_date" => "soon")[:error])
  end

  test "refuses an account the user cannot read" do
    assert_raises(ActiveRecord::RecordNotFound) do
      call_tool("account_id" => accounts(:connected).id, "user" => users(:family_member))
    end
  end

  private
    def call_tool(params)
      Assistant::Function::GetCreditCardInterestProjection.new(params.delete("user") || @user).call(params)
    end
end
