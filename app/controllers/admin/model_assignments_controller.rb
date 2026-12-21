module Admin
  class ModelAssignmentsController < Admin::ApplicationController
    private

    def resource_params
      attributes = super
      checked = attributes.delete(:inference_model_ids)
      existing = requested_resource if action_name == "update"
      return attributes unless checked && (attributes[:function] || existing&.function) == "inference"

      options = JsonObjectColumns.coerce(attributes.to_h.fetch(:options) { existing&.options })
      return attributes unless options.is_a?(Hash) # Let the model reject malformed JSON.

      # Rails includes a blank hidden value so clearing every box is explicit.
      # Keep invalid values intact for validation instead of coercing e.g. "7x" to 7.
      ids = checked.excluding("").map do |id|
        id.is_a?(String) && id.match?(/\A[1-9]\d{0,18}\z/) ? id.to_i : id
      end
      options = options.except("inference_model_ids")
      options["inference_model_ids"] = ids if ids.any?
      attributes.merge(options: options)
    end
  end
end
