require "administrate/field/base"

module Administrate
  module Field
    class InferenceModels < Base
      def self.permitted_attribute(attr, _options = nil)
        { attr => [] }
      end

      # Keep checked items in their configured order on subsequent edits.
      def choices
        selected = Array(data)
        models = AiModel.active.for_function(:inference).merge(AiProvider.active).includes(:ai_provider)
        models.sort_by { |model| [ selected.index(model.id) || selected.size, model.ai_provider.name, model.api_model_id ] }
      end

      def label(model)
        name = [ model.display_name.presence, model.api_model_id ].compact.uniq.join(" / ")
        inputs = model.capabilities["supports_vision"] == true ? "Text and images" : "Text only"
        "#{model.ai_provider.name} · #{name} · #{inputs}"
      end
    end
  end
end
