require "test_helper"
require Rails.root.join("db/migrate/20261226170100_provision_saaras_v4.rb")

class ProvisionSaarasV4Test < ActiveSupport::TestCase
  def run_migration
    ActiveRecord::Migration.suppress_messages { ProvisionSaarasV4.new.up }
  end

  test "adds the model and its price once" do
    provider = create(:ai_provider, name: "Sarvam", kind: "sarvam")
    2.times { run_migration }

    model = AiModel.find_by!(api_model_id: "saaras:v4")
    assert_equal provider, model.ai_provider
    assert_equal({ "accepts_audio" => true, "can_transcribe" => true }, model.capabilities)
    assert_equal BigDecimal("0.006"), AudioModelPrice.find_by!(provider: "Sarvam", model: "saaras:v4").price_per_minute
    assert_equal [ 1, 1 ], [ AiModel, AudioModelPrice ].map(&:count)
    assert_equal 0, ModelAssignment.count
  end

  test "never overwrites an operator's price" do
    create(:ai_provider, name: "Sarvam", kind: "sarvam")
    create(:audio_model_price, provider: "Sarvam", model: "saaras:v4", price_per_minute: 0.005)
    run_migration

    assert_equal BigDecimal("0.005"), AudioModelPrice.find_by!(model: "saaras:v4").price_per_minute
  end

  test "leaves an environment without Sarvam alone" do
    run_migration
    assert_equal [ 0, 0 ], [ AiModel, AudioModelPrice ].map(&:count)
  end
end
