class ModelAssignment < ApplicationRecord
  include JsonObjectColumns

  SCOPES = %w[System Account Template Page].freeze
  FUNCTIONS = %w[asr structuring ocr inference].freeze
  MAX_INFERENCE_ALTERNATIVES = 12

  belongs_to :ai_model
  belongs_to :fallback_ai_model, class_name: "AiModel", optional: true

  # Per-assignment knobs read by Llm::ConfigResolver (e.g. {"asr_mode": "translate"}).
  # Edited as JSON text in the admin UI, so it MUST be coerced to a Hash — a
  # String here crashes every resolver call.
  json_object_columns :options

  validates :scope_type, presence: true, inclusion: { in: SCOPES }
  validates :function, presence: true, inclusion: { in: FUNCTIONS }
  validates :scope_type, uniqueness: { scope: %i[scope_id function] }
  validate :scope_id_presence
  validate :inference_assignment, if: -> { function == "inference" }

  # One ordered list for both discovery and submission. Never pass unvalidated
  # JSON to Active Record's ID coercion or promote an alternative to primary.
  def inference_models
    ids = inference_model_ids
    return [] unless ai_model && ids
    return [ ai_model ] if ids.empty?

    extras = AiModel.includes(:ai_provider).where(id: ids).index_by(&:id)
    [ ai_model, *extras.values_at(*ids).compact ]
  end

  def inference_model_ids
    return unless options.is_a?(Hash)

    ids = options.fetch("inference_model_ids", [])
    return unless ids.is_a?(Array) && ids.size <= MAX_INFERENCE_ALTERNATIVES
    return unless ids.all? { |id| id.is_a?(Integer) && id.between?(1, 2**63 - 1) }
    return if ids.include?(ai_model_id) || ids.uniq.size != ids.size

    ids
  end

  private

  def inference_assignment
    errors.add(:scope_type, "must be Account or System for inference") unless %w[Account System].include?(scope_type)
    errors.add(:fallback_ai_model, "must be blank for inference") if fallback_ai_model_id
    errors.add(:ai_model, "must support inference") unless ai_model&.serves?(:inference)
    return unless options.is_a?(Hash) && options.key?("inference_model_ids")

    ids = inference_model_ids
    unless ids
      errors.add(:options, "inference_model_ids must be an array of up to #{MAX_INFERENCE_ALTERNATIVES} " \
                           "distinct additional integer model IDs")
      return
    end

    models = inference_models
    if models.size != ids.size + 1 || !models.all? { |model| model.serves?(:inference) }
      errors.add(:options, "inference_model_ids must reference existing inference models")
    elsif models.uniq { |model| [ model.ai_provider.name, model.api_model_id ] }.size != models.size
      errors.add(:options, "each inference provider name and model ID pair must be unique")
    end
  end

  def scope_id_presence
    if scope_type == "System" && scope_id.present?
      errors.add(:scope_id, "must be blank for System scope")
    elsif %w[Account Template Page].include?(scope_type) && scope_id.blank?
      errors.add(:scope_id, "is required for #{scope_type} scope")
    end
  end
end
