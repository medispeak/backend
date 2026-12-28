require "test_helper"

class OpenaiCatalogTest < ActiveSupport::TestCase
  test "provision! is a no-op when the OpenAI provider does not exist" do
    assert_no_difference([ "AiModel.count", "ModelPrice.count" ]) do
      assert_nil OpenaiCatalog.provision!
    end
  end

  test "provision! creates each model with its capabilities and a token price" do
    provider = create(:ai_provider, name: "OpenAI", base_url: "https://api.openai.com/")
    OpenaiCatalog.provision!

    OpenaiCatalog::MODELS.each do |slug, attrs|
      model = AiModel.find_by!(ai_provider: provider, api_model_id: slug)
      assert_equal attrs[:display_name], model.display_name
      assert_equal attrs[:capabilities], model.capabilities

      price = ModelPrice.current.find_by(provider: "OpenAI", model: slug)
      assert price, "token price for #{slug}"
      assert_equal attrs[:input_per_million], price.input_per_million.to_f
    end
  end

  test "the models it provisions serve both OCR and structuring" do
    create(:ai_provider, name: "OpenAI", base_url: "https://api.openai.com/")
    OpenaiCatalog.provision!

    OpenaiCatalog::MODELS.each_key do |slug|
      model = AiModel.find_by!(api_model_id: slug)
      assert model.capability?(:supports_vision), "#{slug} must be usable for OCR"
      assert model.capability?(:supports_pdf), slug
      assert model.capability?(:can_structure), "#{slug} must be usable for structuring"
      # OcrStage asks for up to MAX_MAX_TOKENS; a ceiling below that would make
      # the adapter clamp a long report for no reason.
      assert_operator model.capabilities["max_output_tokens"], :>=,
                      Scribe::OcrStage::MAX_MAX_TOKENS, slug
    end
  end

  test "provision! adds GPT-6 Luna on high reasoning effort" do
    provider = create(:ai_provider, name: "OpenAI", base_url: "https://api.openai.com/")
    OpenaiCatalog.provision!

    model = AiModel.find_by!(ai_provider: provider, api_model_id: "gpt-6-luna")
    assert_equal "high", model.capabilities["reasoning_effort"]
  end

  test "provision! is idempotent and never overwrites an operator's rows" do
    create(:ai_provider, name: "OpenAI", base_url: "https://api.openai.com/")
    OpenaiCatalog.provision!
    slug = OpenaiCatalog::MODELS.keys.first
    AiModel.find_by!(api_model_id: slug).update!(display_name: "custom")

    assert_no_difference([ "AiModel.count", "ModelPrice.count" ]) { OpenaiCatalog.provision! }
    assert_equal "custom", AiModel.find_by!(api_model_id: slug).display_name
  end

  test "repeated input gets its own price, and an operator's stays" do
    create(:ai_provider, name: "OpenAI", base_url: "https://api.openai.com/")
    OpenaiCatalog.provision!
    price = ModelPrice.find_by!(model: "gpt-6-luna")
    assert_nil price.cached_input_per_million

    OpenaiCatalog.provision_cached_input_prices!
    assert_equal 0.01, price.reload.cached_input_per_million

    price.update!(cached_input_per_million: 0.02)
    OpenaiCatalog.provision_cached_input_prices!
    assert_equal 0.02, price.reload.cached_input_per_million

    [ { input_per_million: 0.2 }, { output_per_million: 0.6 }, { currency: "EUR" } ].each do |change|
      own = price.dup.tap { |row| row.update!(cached_input_per_million: nil, **change) }
      OpenaiCatalog.provision_cached_input_prices!
      assert_nil own.reload.cached_input_per_million, change
    end
  end
end
