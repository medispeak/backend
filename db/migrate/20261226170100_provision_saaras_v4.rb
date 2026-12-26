# Adds Sarvam's Saaras v4 speech-to-text model on environments whose DB already
# exists (so db:seed does not re-run). Selectable only: no assignment is changed,
# so nothing switches model until an operator picks it.
class ProvisionSaarasV4 < ActiveRecord::Migration[8.1]
  def up
    provider = AiProvider.find_by(name: "Sarvam")
    return unless provider

    AiModel.find_or_create_by!(ai_provider: provider, api_model_id: "saaras:v4") do |m|
      m.display_name = "Sarvam Saaras v4 (Indic + global English)"
      m.capabilities = { "accepts_audio" => true, "can_transcribe" => true }
    end

    # ₹0.49 a minute on Sarvam's pay-as-you-go plan, rounded up in dollars.
    price = AudioModelPrice.find_or_initialize_by(provider: "Sarvam", model: "saaras:v4")
    if price.new_record?
      price.update!(price_per_minute: 0.006, currency: "USD", effective_at: Time.current)
    end
  end

  def down
    # Configuration rows; leave them in place.
  end
end
