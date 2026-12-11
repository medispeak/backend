# Provisions the native Gemini API provider and Google's Gemini Transcribe 1
# ASR model on environments whose DB already exists (so db:seed does not
# re-run). Idempotent: only creates missing rows and backfills the API key from
# ENV. Never overwrites an operator's existing config.
#
# Selectable only: no assignment is changed, so nothing switches model until an
# operator picks one.
class ProvisionGeminiTranscribe1 < ActiveRecord::Migration[8.1]
  BASE_URL = "https://generativelanguage.googleapis.com".freeze

  def up
    # Matched on kind as well as name: an operator may already have a "Gemini"
    # openai_compatible row for chat models, and attaching the transcribe model
    # to it would route ASR through the wrong adapter.
    provider = AiProvider.find_or_create_by!(name: "Gemini", kind: "gemini") do |p|
      p.base_url = BASE_URL
      p.api_key = ENV["GEMINI_API_KEY"] if ENV["GEMINI_API_KEY"].present?
    end

    # Backfill when the provider row predates the secret being set.
    if ENV["GEMINI_API_KEY"].present? && provider.api_key.blank?
      provider.update!(api_key: ENV["GEMINI_API_KEY"])
    end

    AiModel.find_or_create_by!(ai_provider: provider, api_model_id: "gemini-transcribe-1") do |m|
      m.display_name = "Gemini Transcribe 1 (Gemini API)"
      m.capabilities = { "accepts_audio" => true, "can_transcribe" => true }
    end

    # Billed in tokens ($1.25/M audio in, $7.50/M text out); Google's blended
    # rate at 25 audio tokens/s and ~175 text tokens/min is $0.0032/min.
    price = AudioModelPrice.find_or_initialize_by(provider: "Gemini", model: "gemini-transcribe-1")
    if price.new_record?
      price.update!(price_per_minute: 0.0032, currency: "USD", effective_at: Time.current)
    end
  end

  def down
    # Configuration rows; leave them in place.
  end
end
