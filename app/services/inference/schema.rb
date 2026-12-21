module Inference
  # Only pass a small, bounded JSON Schema subset to the validator and provider.
  # In particular, clients cannot supply references, custom dialects or regexes.
  class Schema
    def self.valid?(schema)
      schema.is_a?(Hash) && schema["type"] == "object" && JSON.generate(schema).bytesize <= 16.kilobytes &&
        new.valid_node?(schema)
    end

    def valid_node?(node, depth = 1)
      return false unless node.is_a?(Hash) && depth <= 8

      case node["type"]
      when "object"
        object?(node, depth)
      when "array"
        (node.keys - %w[type items minItems maxItems]).empty? &&
          bounds?(node, "minItems", "maxItems") && valid_node?(node["items"], depth + 1)
      when "string"
        (node.keys - %w[type minLength maxLength enum]).empty? &&
          bounds?(node, "minLength", "maxLength") && enum?(node)
      when "integer", "number"
        (node.keys - %w[type minimum maximum]).empty? && bounds?(node, "minimum", "maximum", numeric: true)
      when "boolean"
        node.keys == [ "type" ]
      else
        false
      end
    end

    private

    def object?(node, depth)
      properties, required = node.values_at("properties", "required")
      return false unless node.keys.sort == %w[additionalProperties properties required type] &&
        node["additionalProperties"] == false && properties.is_a?(Hash) && properties.any? &&
        required.is_a?(Array) && required.all?(String) && required.sort == properties.keys.sort

      properties.all? do |name, value|
        name.match?(/\A[A-Za-z_][A-Za-z0-9_.-]{0,127}\z/) && valid_node?(value, depth + 1)
      end
    end

    def bounds?(node, lower, upper, numeric: false)
      valid = node.slice(lower, upper).values.all? do |v|
        numeric ? v.is_a?(Numeric) && v.finite? : v.is_a?(Integer) && v >= 0
      end
      valid && (!node.key?(lower) || !node.key?(upper) || node[lower] <= node[upper])
    end

    def enum?(node)
      return true unless node.key?("enum")

      values = node["enum"]
      values.is_a?(Array) && values.any? && values.all?(String) && values.uniq.size == values.size
    end
  end
end
