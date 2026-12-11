require "test_helper"
require Rails.root.join("db/migrate/20261211100000_provision_gemini_transcribe_1.rb")

class ProvisionGeminiTranscribe1Test < ActiveSupport::TestCase
  def run_migration
    ActiveRecord::Migration.suppress_messages { ProvisionGeminiTranscribe1.new.up }
  end

  def gemini_model
    AiModel.find_by!(api_model_id: "gemini-transcribe-1")
  end

  test "provisions the native Gemini provider, the transcribe model and its price, idempotently" do
    2.times { run_migration }

    provider = AiProvider.find_by!(kind: "gemini")
    assert_equal "Gemini", provider.name
    assert_equal "https://generativelanguage.googleapis.com", provider.base_url
    assert_equal provider, gemini_model.ai_provider
    assert_equal "Gemini Transcribe 1 (Gemini API)", gemini_model.display_name
    assert_equal({ "accepts_audio" => true, "can_transcribe" => true }, gemini_model.capabilities)
    assert_equal BigDecimal("0.0032"), AudioModelPrice.find_by!(provider: "Gemini", model: "gemini-transcribe-1").price_per_minute

    assert_equal 1, AiProvider.where(kind: "gemini").count
    assert_equal 1, AiModel.where(api_model_id: "gemini-transcribe-1").count
    assert_equal 1, AudioModelPrice.where(model: "gemini-transcribe-1").count
  end

  test "never attaches the transcribe model to an existing openai_compatible 'Gemini' row" do
    compat = AiProvider.create!(name: "Gemini", kind: "openai_compatible",
                                base_url: "https://generativelanguage.googleapis.com/v1beta/openai/")
    run_migration

    assert_equal "gemini", gemini_model.ai_provider.kind
    assert_empty compat.reload.ai_models
  end

  test "backfills the API key from ENV onto a keyless provider row" do
    run_migration
    assert_nil AiProvider.find_by!(kind: "gemini").api_key

    with_env("GEMINI_API_KEY" => "gm_from_env") { run_migration }
    assert_equal "gm_from_env", AiProvider.find_by!(kind: "gemini").api_key
  end

  test "never overwrites an operator's price" do
    AudioModelPrice.create!(provider: "Gemini", model: "gemini-transcribe-1", price_per_minute: 0.005,
                            currency: "USD", effective_at: 1.day.ago)
    run_migration

    assert_equal BigDecimal("0.005"), AudioModelPrice.find_by!(model: "gemini-transcribe-1").price_per_minute
  end

  private

  def with_env(vars)
    previous = vars.keys.index_with { |k| ENV[k] }
    vars.each { |k, v| ENV[k] = v }
    yield
  ensure
    previous.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
  end
end
