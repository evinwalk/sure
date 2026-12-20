# Saves the "Sophtron balance meaning" select on a liability's edit form.
module SophtronBalanceSignSettings
  extend ActiveSupport::Concern

  private
    def update_sophtron_settings
      sophtron_params = params.permit(account: { sophtron: [ :balance_sign_override ] })
        .dig(:account, :sophtron)
      return if sophtron_params.blank?

      override = sophtron_balance_sign(sophtron_params[:balance_sign_override])

      provider_account = @account.provider_account_for("SophtronAccount")
      return unless provider_account.present?

      provider_account.apply_balance_sign_override!(override)
    rescue StandardError => e
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "error",
        message: "Failed to apply Sophtron balance sign override",
        source: "#{self.class.name}#update_sophtron_settings",
        provider_key: "sophtron",
        family: Current.family,
        account: @account,
        account_provider: provider_account&.account_provider,
        metadata: { error_class: e.class.name, error_message: e.message, balance_sign_override: override }
      )
      flash.delete(:notice)
      flash[:alert] = t("#{controller_name}.update.sophtron_balance_sign_error")
    end

    # Blank means automatic. Anything else unsupported fails model validation.
    def sophtron_balance_sign(value)
      value.presence
    end
end
