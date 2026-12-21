module Inference
  class Request
    class Invalid < StandardError; end
    class TooLarge < Invalid; end

    MAX_BYTES = 24.megabytes
    MAX_IMAGES = 8
    REQUIRED = %w[provider model instructions input schema max_tokens].freeze

    attr_reader :provider, :model, :instructions, :input, :schema, :max_tokens, :documents

    def self.read(io)
      body = io.read(MAX_BYTES + 1)
      raise Invalid unless body
      raise TooLarge if body.bytesize > MAX_BYTES
      raise Invalid unless body.force_encoding(Encoding::UTF_8).valid_encoding?

      new(JSON.parse(body, max_nesting: 20, allow_duplicate_key: false, allow_comments: false))
    rescue JSON::ParserError, JSON::GeneratorError
      raise Invalid
    end

    def self.identifier?(name)
      name.is_a?(String) && name.present? && name.size <= 128 && name == name.strip && name.match?(/\A[[:print:]]+\z/)
    end

    def initialize(data)
      raise Invalid unless data.is_a?(Hash) && (data.keys - REQUIRED - [ "images" ]).empty?

      @provider, @model, @instructions, @input, @schema, @max_tokens = data.values_at(*REQUIRED)
      raise Invalid unless self.class.identifier?(provider) && self.class.identifier?(model)
      raise Invalid unless text?(instructions, 16.kilobytes) && text?(input, 32.kilobytes)
      raise Invalid unless max_tokens.is_a?(Integer) && max_tokens.between?(1, 4096)
      raise Invalid unless Schema.valid?(schema)

      @documents = []
      return unless data.key?("images")

      images = data["images"]
      raise Invalid unless images.is_a?(Array) && images.length.between?(1, MAX_IMAGES)

      @documents = images.map { |image| { data: Png.decode(image), content_type: "image/png" } }
    end

    private

    def text?(value, limit)
      value.is_a?(String) && value.bytesize <= limit && value.present? && !value.match?(/[\p{Cc}&&[^\n\r\t]]/)
    end
  end
end
